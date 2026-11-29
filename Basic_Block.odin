
package porth

import isa "core:rexcode/isa"

// NOT a `blocc` !!
Basic_Block :: struct {
    begin,end: int, // [begin, end) in c.ops
    successors: [2]int,
    successor_count: int,
    label: u32,

    stack: Type_Stack,
    bindings: Type_Stack,
    reachable: bool,
}

map_out_basic_blocks_for_me :: proc(
    ch: ^Checker, 
    procc: ^Proc,
    labels: ^[dynamic]isa.Label_Definition,
    allocator := context.allocator
) -> [dynamic]Basic_Block {

    begin := int(procc.addr) + 1
    end := begin + procc.size + 1

    blocks := make([dynamic]Basic_Block, allocator)
    block_begin := begin
    leaders := find_leaders(ch, procc, allocator)
    for ip in begin+1..<end {
        if leaders[ip] {
            append(&blocks, Basic_Block {
                begin = block_begin,
                end = ip,
            })
            block_begin = ip
        }
    }
    append(&blocks, Basic_Block {
        begin = block_begin,
        end = end
    })

    ip_to_block := make([]int, end - begin, allocator)
    for i in 0..<len(ip_to_block) {
        ip_to_block[i] = -1
    }
    for block, i in blocks {
        ip_to_block[block.begin - begin] = i
    }
    mark_successors(ch, begin, blocks[:], ip_to_block)

    for i in 0..<len(blocks) {
        block := &blocks[i]
        snap := ch.snapshots[block.begin]
        block.reachable = snap.visited
        block.stack = snap.stack
        block.bindings = snap.ret
    }

    for i in 0..<len(blocks) {
        if blocks[i].reachable {
            blocks[i].label = isa.label_forward(labels)
        }
    }

    return blocks
}

find_leaders :: proc(c: ^Compiler, procc: ^Proc, allocator := context.allocator) -> []bool {
    /*  BASIC BLOCK LEADER DISCOVERY RULES:
        1. first instruction of the procedure is a leader
        2. Every jump target is a leader
        3. Every instruction following a jump or return is a leader
    */

    begin := int(procc.addr) + 1
    end := begin + procc.size + 1
    leaders := make([]bool, len(c.ops), allocator)
    leaders[begin] = true

    for ip in begin..<end {
        op := c.ops[ip]

        #partial switch op.kind {
        case .IF, .IFSTAR, .DO, .ELSE:
            target := ip + int(op.operand)
            assert(target >= begin && target < end)
            leaders[target] = true
            if ip+1 < end {
                leaders[ip+1] = true
            }

        case .END_WHILE:
            target := ip - int(op.operand)
            assert(target >= begin && target < end)
            leaders[target] = true
            if ip+1 < end {
                leaders[ip+1] = true
            }

        case .RET:
            if ip+1 < end {
                leaders[ip+1] = true
            }
        }
    }
    return leaders
}

mark_successors :: proc(c: ^Compiler, begin: int, blocks: []Basic_Block, ip_to_block: []int) {
    for i in 0..<len(blocks) {
        block := &blocks[i]
        ip := block.end - 1
        op := c.ops[ip]

        #partial switch op.kind {
        case .IF, .IFSTAR, .DO:
            target := ip + int(op.operand)
            //true
            assert(i+1 < len(blocks))
            block.successors[0] = i+1
            //false
            block.successors[1] = ip_to_block[target - begin]
            assert(block.successors[1] >= 0)
            block.successor_count = 2

        case .ELSE:
            target := ip + int(op.operand)
            block.successors[0] = ip_to_block[target - begin]
            assert(block.successors[0] >= 0)
            block.successor_count = 1
        
        case .END_WHILE:
            target := ip - int(op.operand)
            block.successors[0] = ip_to_block[target - begin]
            assert(block.successors[0] >= 0)
            block.successor_count = 1

        case .RET:
            block.successor_count = 0

        case:
            assert(i+1 < len(blocks))
            block.successors[0] = i+1
            block.successor_count = 1
        }
    }
}
