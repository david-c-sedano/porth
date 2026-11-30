
/*  -------------------------------- PORTH x86 JIT BACKEND -----------------------------------------
    the goal here is not to generate optimized machine code, but to generate *sensible* machine code 
    which involves some rudimentary optimizations...
        1. register allocation local to each basic block
           try to keep stack values in registers rather than constantly pushing/popping
        2. prevent `dup swap over rot drop` from emitting instructions
        3. no separate runtime binding stack for `let` and `peek`
        4. recycling of spill slots based on value lifetimes
           made possible thanks to reference counting
        5. unreachable code elimination which was surprisingly easy thanks to the Checker

    No SSA or whatever fancy optimization passes. 
    Only what is hopefully reasonably intelligent code generation
*/

package porth

fiat_executio :: proc(jit: ^x86_Jit) {
    Entry :: proc "sysv" (jit: ^x86_Jit)
    entry := cast(Entry) rawptr(raw_data(jit.code))
    entry(jit)
}

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:mem"

import isa "core:rexcode/isa"
import x86 "core:rexcode/isa/x86"
import vmem "core:mem/virtual"

/* GENERATING CODE FOR THE x86-69 !!!! */
x86_Generator :: struct {
    buffer: [dynamic]x86.Instruction,
    code_buffer: []u8,
    labels: [dynamic]x86.Label_Definition,
    temp_asm: strings.Builder,

    proc_labels: []u32,
    #subtype using jit: x86_Jit,

    allocator: runtime.Allocator,
}

x86_Jit :: struct {
    arena: vmem.Arena,
    code_mapping: []u8,
    code,globals: []u8,
    strlits: []string,
    strlit_ptrs,proc_addrs: []rawptr,
    globals_base: [^]u8,
    proc_table,strlit_table: [^]rawptr,

    argc: u64,
    argv,envp: rawptr,

    syscall: proc "sysv" (jit: ^x86_Jit, number: u64, args: [^]u64, count: u64) -> u64,
    print: proc "sysv" (jit: ^x86_Jit, value: u64),
    odin_ctx: runtime.Context,
}

// register that holds the JIT
x86_JIT :: x86.R14

init_x86_generator :: proc(gen: ^x86_Generator, allocator := context.allocator) {
    gen.allocator = allocator
    gen.buffer = make([dynamic]x86.Instruction, allocator)
    gen.labels = make([dynamic]x86.Label_Definition, allocator)
    gen.temp_asm = strings.builder_make(allocator)
}

lower_program_to_x86 :: proc(gen: ^x86_Generator, ch: ^Checker, disasm := false) {
    jit := &gen.jit
    _= vmem.arena_init_growing(&jit.arena)
    arena_alloc := vmem.arena_allocator(&jit.arena)

    jit.proc_addrs = make([]rawptr, len(ch.procs), arena_alloc)
    jit.proc_table = raw_data(gen.proc_addrs)
    jit.globals = make([]u8, int(ch.global_mem_size), arena_alloc)
    jit.globals_base = raw_data(gen.globals)

    // init jit strings
    count := len(ch.strlits)
    jit.strlits = make([]string, count, arena_alloc)
    jit.strlit_ptrs = make([]rawptr, count, arena_alloc)
    for str, i in ch.strlits {
        data := make([]u8, len(str)+1, arena_alloc)
        copy(data, transmute([]u8) str)
        data[len(str)] = 0
        jit.strlits[i] = cast(string) data[:len(str)]
        jit.strlit_ptrs[i] = rawptr(raw_data(data))
    }
    jit.strlit_table = raw_data(gen.strlit_ptrs)

    gen.proc_labels = make([]u32, len(ch.procs), gen.allocator)
    main_id := -1
    for procc, i in ch.procs {
        gen.proc_labels[i] = isa.label_forward(&gen.labels)
        // PYTHON be like:
        if procc.name == "main" {
            main_id = i
        }
    }
    assert(main_id >= 0)

    // ENTRY TRAMPOLINE
    emit_x86(gen, {
        x86.inst_r(.PUSH, x86_JIT),
        x86.inst_r_r(.MOV, x86_JIT, x86.RDI),
        x86.inst_r_r(.XOR, x86.EAX, x86.EAX),
        x86.inst_rel(.CALL, gen.proc_labels[main_id], 4),
        x86.inst_r(.POP, x86_JIT),
        x86.inst_none(.RET),
    })

    for i in 0..<len(ch.procs) {
        isa.label_set_at(&gen.labels, gen.proc_labels[i], &gen.buffer)
        lower_proc_to_x86(gen, ch, &ch.procs[i])
    }

    assemble_x86(gen, disasm)
}

make_x86_exe :: proc(gen: ^x86_Generator) {
    jit := &gen.jit
    assert(len(jit.code_mapping) == 0)
    assert(len(gen.code_buffer) > 0)

    size := mem.align_forward_uint(uint(len(gen.code_buffer)), uint(mem.PAGE_SIZE))
    mapping,_ := vmem.reserve_and_commit(size)
    copy(mapping, gen.code_buffer)
    _= vmem.protect(raw_data(mapping), size, { .Read, .Execute })
    jit.code_mapping = mapping
    jit.code = mapping[:len(gen.code_buffer)]

    for label, i in gen.proc_labels {
        offset := int(gen.labels[label])
        assert(offset >= 0 && offset < len(jit.code))
        jit.proc_addrs[i] = rawptr(mem.ptr_offset(raw_data(jit.code), offset))
    }
}

nuke_x86_exe :: proc(jit: ^x86_Jit) {
    if len(jit.code_mapping) != 0 {
        vmem.release(raw_data(jit.code_mapping), uint(len(jit.code_mapping)))
    }
    vmem.arena_destroy(&jit.arena)
    jit^={}
}

lower_proc_to_x86 :: proc(gen: ^x86_Generator, ch: ^Checker, procc: ^Proc) {
    c := &ch.compiler

    /* map out basic blocks for control flow */
    blocks := map_out_basic_blocks_for_me(
        ch, procc,
        &gen.labels,
        gen.allocator
    )

    /* register allocator init and prologue */
    a: Register_Allocator
    a.stack = make([dynamic]Ref_Id, gen.allocator)
    a.bindings = make([dynamic]Ref_Id, gen.allocator)
    a.values = make([dynamic]Ref_Count, gen.allocator)
    a.owners = make(map[x86.Register]Ref_Id, gen.allocator)
    a.spills = make(map[Ref_Id]int, gen.allocator)
    a.free_spills = make([dynamic]int, gen.allocator)

    a.local_frame_bytes = int(c.ops[int(procc.addr)].operand)

    /* PROLOGUE */
    emit_x86(gen, { 
        x86.inst_r(.PUSH, x86.RBP),
        x86.inst_r_r(.MOV, x86.RBP, x86.RSP),
    })
    // placeholder for frame size
    frame_patch := len(gen.buffer)
    emit_x86(gen, {
        x86.inst_r_i(.SUB, x86.RSP, 0, 4)
    })
 
    // provide a "backing" location for a stack value
    back_stack_value :: proc(
        gen: ^x86_Generator, 
        a: ^Register_Allocator
    ) -> (Ref_Id, x86.Register) {

        id := Ref_Id(len(a.values))
        append(&a.values, Ref_Count { count = 1 })
        reg := alloc_reg(gen, a, id)
        a.values[int(id)].loc = x86.op_reg(reg)
        append(&a.stack, id)
        return id, reg
    }

    // push a stack value into a "backing"
    push_into :: proc(
        gen: ^x86_Generator, 
        a: ^Register_Allocator, 
        id: Ref_Id, 
        dest: x86.Register
    ) {
        value := a.values[int(id)]
        #partial switch value.loc.kind {
        case .REGISTER:
            if value.loc.reg != dest {
                emit_x86(gen, { x86.inst_r_r(.MOV, dest, value.loc.reg) })
            }
        case .MEMORY:
            emit_x86(gen, { x86.inst_r_m(.MOV, dest, value.loc.mem, 8) })

        case: assert(false, "bad value location")
        }
    }

    window :: proc(a: ^Register_Allocator) -> x86.Memory {
        offset := a.local_frame_bytes + 8
        return x86.mem_base_disp(x86.RBP, -i32(offset))
    }

    call_slot :: proc(a: ^Register_Allocator, index: int) -> x86.Memory {
        assert(index >= 0 && index < a.call_slots)
        offset := a.local_frame_bytes + 8 + a.home_slots * 8 + a.call_slots * 8
        return x86.mem_base_disp(x86.RBP, -i32(offset) + i32(index * 8))
    }

    // self explanatory
    put_into_call_slot :: proc(
        gen: ^x86_Generator, 
        a: ^Register_Allocator, 
        index: int, 
        reg: x86.Register
    ) {
        emit_x86(gen, { x86.inst_m_r(.MOV, call_slot(a, index), 8, reg) })
    }

    // pop the stack, caller must release the reference
    pop_from :: proc(a: ^Register_Allocator) -> Ref_Id {
        assert(len(a.stack) > 0)
        return pop(&a.stack)
    }

    retain :: proc(a: ^Register_Allocator, id: Ref_Id) {
        assert(a.values[int(id)].count > 0)
        a.values[int(id)].count += 1
    }

    /* PREPASS */
    for block in blocks {
        if !block.reachable {
            continue
        }
        a.home_slots = max(a.home_slots, block.stack.count + block.bindings.count)

        for ip in block.begin..<block.end {
            op := c.ops[ip]
            #partial switch op.kind {
            case .CALL, .CALL_LIKE:
                callee := &c.procs[int(op.operand)]
                a.call_slots = max(a.call_slots, max(callee.ins.count, callee.outs.count))

            case .INTRINSIC:
                intrinsic := cast(Intrinsic) op.operand
                if .SYSCALL0 <= intrinsic && intrinsic <= .SYSCALL6 {
                    n := int(intrinsic) - int(Intrinsic.SYSCALL0)
                    a.call_slots = max(a.call_slots, n)
                }
            }
        }
    }

    /* ARGUMENT WINDOW HANDLING */
    emit_x86(gen, { x86.inst_m_r(.MOV, window(&a), 8, x86.RAX) })
    for i in 0..<procc.ins.count {
        emit_x86(gen, { 
            x86.inst_r_m(.MOV, x86.RDX, x86.mem_base_disp(x86.RAX, i32(i*8)), 8),
            x86.inst_m_r(.MOV, alloc_home(&a, i), 8, x86.RDX),
        })
    }

    /* this is where the LOWERING happens !!! */
    for block in blocks {
        if !block.reachable {
            continue
        }

        enter_block(&a, block)

        isa.label_set_at(&gen.labels, block.label, &gen.buffer)

        for ip in block.begin..<block.end {
            op := c.ops[ip]

            switch op.kind {
            case .CAST:
                // TYPE ERASURE BABYYYYY
            case .PREP_PROC,.INLINED,.WHILE,.END_IF:
                // mickey mouse.

            case .PUSH_INT, 
                 .PUSH_BOOL, 
                 .PUSH_PTR,
                 .PUSH_ADDR_OF:
                _,reg := back_stack_value(gen, &a)
                emit_x86(gen, { x86.inst_r_i(.MOV, reg, transmute(i64) op.operand, 8) })

            case .PUSH_STR,.PUSH_CSTR:
                index := int(op.operand)
                if op.kind == .PUSH_STR {
                    _,reg := back_stack_value(gen, &a)
                    emit_x86(gen, { x86.inst_r_i(.MOV, reg, i64(len(c.strlits[index])), 8) })
                }
                
                _,reg := back_stack_value(gen, &a)
                emit_x86(gen, {
                    x86.inst_r_m(.MOV, reg, x86_jit_field(offset_of(x86_Jit, strlit_table)), 8),
                    x86.inst_r_m(.MOV, reg, x86.mem_base_disp(reg, i32(index * 8)), 8),
                })

            case .BIND_LET:
                for _ in 0..<int(op.operand) {
                    id := pop_from(&a)
                    append(&a.bindings, id)
                }
            case .BIND_PEEK:
                for i in 0..<int(op.operand) {
                    id := a.stack[len(a.stack) - 1 - i]
                    retain(&a, id)
                    append(&a.bindings, id)
                }
            case .PUSH_BIND:
                depth := int(op.operand)
                id := a.bindings[len(a.bindings) - 1 - depth]
                retain(&a, id)
                append(&a.stack, id)
            case .UNBIND:
                for _ in 0..<int(op.operand) {
                    release(&a, pop(&a.bindings))
                }

            case .PUSH_LOCAL_MEM, .PUSH_LOCAL_VAR:
                offset := op.operand
                if op.kind == .PUSH_LOCAL_VAR {
                    offset >>= 32
                }
                offset -= u64(len(a.bindings)) * 8
                disp := i64(offset) - i64(a.local_frame_bytes)
                assert(disp >= -0x80000000 && disp <= 0x7fffffff)
                _,reg := back_stack_value(gen, &a)
                emit_x86(gen, { x86.inst_r_m(.LEA, reg, x86.mem_base_disp(x86.RBP, i32(disp)), 8) })

            case .PUSH_GLOBAL_MEM, .PUSH_GLOBAL_VAR:
                offset := op.operand

                if op.kind == .PUSH_GLOBAL_VAR {
                    found := false
                    for _,var in c.global_vars {
                        if var.global_id == int(op.operand) {
                            offset = var.offset
                            found = true
                            break
                        }
                    }
                    assert(found)
                }

                _,reg := back_stack_value(gen, &a)
                disp := x86_jit_field(offset_of(x86_Jit, globals_base))
                emit_x86(gen, { x86.inst_r_m(.MOV, reg, disp, 8 ) })

                if offset <= 0x7fffffff {
                    if offset != 0 {
                        disp := x86.mem_base_disp(reg, i32(offset))
                        emit_x86(gen, { x86.inst_r_m(.LEA, reg, disp, 8) })
                    }
                } else {
                    emit_x86(gen, {
                        x86.inst_r_i(.MOV, x86.RAX, transmute(i64) offset, 8),
                        x86.inst_r_r(.ADD, reg, x86.RAX),
                    })
                }

            case .IF, .IFSTAR, .DO:
                assert(ip == block.end - 1)
                assert(block.successor_count == 2)

                cond := pop_from(&a)
                push_into(gen, &a, cond, x86.RDX)
                release(&a, cond)
                exit_block(gen, &a)
                target := blocks[block.successors[1]].label
                emit_x86(gen, { 
                    x86.inst_r_r(.TEST, x86.RDX, x86.RDX),
                    x86.inst_rel(.JZ, target, 4),
                })

            case .ELSE, .END_WHILE:
                assert(ip == block.end - 1)
                assert(block.successor_count == 1)

                exit_block(gen, &a)
                target := blocks[block.successors[0]].label
                emit_x86(gen, { x86.inst_rel(.JMP, target, 4) })

            case .CALL,.CALL_LIKE:
                callee := &c.procs[int(op.operand)]
                if op.kind == .CALL_LIKE {
                    id := pop_from(&a)
                    push_into(gen, &a, id, x86.RDX)
                    release(&a, id)
                }

                for i := callee.ins.count; i>0; i-=1 {
                    id := pop_from(&a)
                    push_into(gen, &a, id, x86.RAX)
                    put_into_call_slot(gen, &a, i-1, x86.RAX)
                    release(&a, id)
                }
                whoops_spill_all(gen, &a)

                if max(callee.ins.count, callee.outs.count) > 0 {
                    emit_x86(gen, { x86.inst_r_m(.LEA, x86.RAX, call_slot(&a, 0), 8) })
                } else {
                    emit_x86(gen, { x86.inst_r_r(.XOR, x86.EAX, x86.EAX) })
                }

                if op.kind == .CALL {
                    emit_x86(gen, { x86.inst_rel(.CALL, gen.proc_labels[int(op.operand)], 4) })
                } else {
                    disp := x86.mem_base_disp(x86_JIT, i32(offset_of(x86_Jit, proc_table)))
                    emit_x86(gen, {
                        x86.inst_r_m(.MOV, x86.RCX, disp, 8),
                        x86.inst_m(.CALL, x86.mem_base_index(x86.RCX, x86.RDX, 8), 8),
                    })
                }

                for i in 0..<callee.outs.count {
                    _,reg := back_stack_value(gen, &a)
                    emit_x86(gen, { x86.inst_r_m(.MOV, reg, call_slot(&a, i), 8) })
                }

            case .RET:
                assert(len(a.stack) == procc.outs.count)
                assert(len(a.bindings) == 0)

                if procc.outs.count > 0 {
                    emit_x86(gen, { x86.inst_r_m(.MOV, x86.RDX, window(&a), 8) })

                    for id, i in a.stack {
                        push_into(gen, &a, id, x86.RAX)
                        disp := x86.mem_base_disp(x86.RDX, i32(i*8))
                        emit_x86(gen, { x86.inst_m_r(.MOV, disp, 8, x86.RAX) })
                    }
                }
                emit_x86(gen, { 
                    x86.inst_r_r(.MOV, x86.RSP, x86.RBP),
                    x86.inst_r(.POP, x86.RBP),
                    x86.inst_none(.RET),
                })

            case .INTRINSIC:
                intrinsic := cast(Intrinsic) op.operand

                switch intrinsic {
                case .PLUS,
                     .MINUS,
                     .MUL,
                     .OR,
                     .AND,
                     .SHL,
                     .SHR,
                     .MAX:
                    rhs := pop_from(&a)
                    lhs := pop_from(&a)
                    lhs_value := a.values[int(lhs)]

                    fast_path := lhs != rhs && lhs_value.count == 1 && lhs_value.loc.kind == .REGISTER
                    if fast_path {
                        dest := lhs_value.loc.reg
                        rhs_loc := a.values[int(rhs)].loc
                        emit_x86_binop(gen, intrinsic, dest, rhs_loc)
                        release(&a, rhs)
                        append(&a.stack, lhs)
                    } else {
                        push_into(gen, &a, lhs, x86.RAX)
                        emit_x86_binop(gen, intrinsic, x86.RAX, a.values[int(rhs)].loc)
                        release(&a, rhs)
                        release(&a, lhs)
                        _,dest := back_stack_value(gen, &a)
                        emit_x86(gen, { x86.inst_r_r(.MOV, dest, x86.RAX) })
                    }

                // I HATE IMPLEMENTING DIVISION!!!!
                case .DIVMOD, .IDIVMOD:
                    rhs := pop_from(&a)
                    lhs := pop_from(&a)
                    if _,occupied := a.owners[x86.RCX]; occupied {
                        spill(gen, &a, x86.RCX)
                    }
                    push_into(gen, &a, lhs, x86.RAX)
                    push_into(gen, &a, rhs, x86.RCX)

                    if intrinsic == .DIVMOD {
                        emit_x86(gen, {
                            x86.inst_r_r(.XOR, x86.EDX, x86.EDX),
                            x86.inst_r(.DIV, x86.RCX),
                        })
                    } else {
                        emit_x86(gen, {
                            x86.inst_none(.CQO),
                            x86.inst_r(.IDIV, x86.RCX),
                        })
                    }

                    release(&a, rhs)
                    release(&a, lhs)
                    _,quotient := back_stack_value(gen, &a)
                    emit_x86(gen, { x86.inst_r_r(.MOV, quotient, x86.RAX) })
                    _,remainder := back_stack_value(gen, &a)
                    emit_x86(gen, { x86.inst_r_r(.MOV, remainder, x86.RDX) })

                case .EQ,
                     .NE,
                     .GT,
                     .LT,
                     .GE,
                     .LE:
                    rhs := pop_from(&a)
                    lhs := pop_from(&a)
                    push_into(gen, &a, lhs, x86.RAX)
                    push_into(gen, &a, rhs, x86.RDX)

                    mnemonic: x86.Mnemonic
                    #partial switch intrinsic {
                    case .EQ: mnemonic = .SETE
                    case .NE: mnemonic = .SETNE
                    case .GT: mnemonic = .SETG
                    case .LT: mnemonic = .SETL
                    case .GE: mnemonic = .SETGE
                    case .LE: mnemonic = .SETLE
                    }
                    emit_x86(gen, {
                        x86.inst_r_r(.CMP, x86.RAX, x86.RDX),
                        x86.inst_r(mnemonic, x86.AL),
                        x86.inst_r_r(.MOVZX, x86.RAX, x86.AL),
                    })
                    
                    release(&a, rhs)
                    release(&a, lhs)
                    _, dest := back_stack_value(gen, &a)
                    emit_x86(gen, {
                        x86.inst_r_r(.MOV, dest, x86.RAX)
                    })

                case .NOT:
                    id := pop_from(&a)
                    value := a.values[int(id)]
                    if value.count == 1 && value.loc.kind == .REGISTER {
                        emit_x86(gen, { x86.inst_r(.NOT, value.loc.reg) })
                        append(&a.stack, id)
                    } else {
                        push_into(gen, &a, id, x86.RAX)
                        release(&a, id)
                        _,dest := back_stack_value(gen, &a)
                        emit_x86(gen, {
                            x86.inst_r_r(.MOV, dest, x86.RAX),
                            x86.inst_r(.NOT, dest),
                        })
                    }

                case .DUP:
                    id := a.stack[len(a.stack)-1]
                    retain(&a, id)
                    append(&a.stack, id)
                case .DROP:
                    release(&a, pop_from(&a))
                case .SWAP:
                    n := len(a.stack)
                    a.stack[n-1],a.stack[n-2] = a.stack[n-2],a.stack[n-1]
                case .OVER:
                    id := a.stack[len(a.stack)-2]
                    retain(&a, id)
                    append(&a.stack, id)
                case .ROT:
                    n := len(a.stack)
                    a.stack[n-3],a.stack[n-2],a.stack[n-1] = a.stack[n-2],a.stack[n-1],a.stack[n-3]

                case .LOAD8, .LOAD16, .LOAD32, .LOAD64, .LOAD_PTR_TO:
                    ptr := pop_from(&a)
                    push_into(gen, &a, ptr, x86.RAX)
                    release(&a, ptr)

                    mem := x86.mem_base_disp(x86.RAX, 0)
                    #partial switch intrinsic {
                    case .LOAD8:  emit_x86(gen, { x86.inst_r_m(.MOVZX, x86.RDX, mem, 1) })
                    case .LOAD16: emit_x86(gen, { x86.inst_r_m(.MOVZX, x86.RDX, mem, 2) })
                    case .LOAD32: emit_x86(gen, { x86.inst_r_m(.MOV,   x86.EDX, mem, 4) })
                    case .LOAD_PTR_TO, 
                         .LOAD64: emit_x86(gen, { x86.inst_r_m(.MOV,   x86.RDX, mem, 8) })
                    }
                    _,dest := back_stack_value(gen, &a)
                    emit_x86(gen, { x86.inst_r_r(.MOV, dest, x86.RDX) })

                case .STORE8, .STORE16, .STORE32, .STORE64, .STORE_PTR_TO:
                    ptr := pop_from(&a)
                    val := pop_from(&a)
                    push_into(gen, &a, ptr, x86.RAX)
                    push_into(gen, &a, val, x86.RDX)
                    mem := x86.mem_base_disp(x86.RAX, 0)

                    #partial switch intrinsic {
                    case .STORE8:  emit_x86(gen, { x86.inst_m_r(.MOV, mem, 1, x86.DL)  })
                    case .STORE16: emit_x86(gen, { x86.inst_m_r(.MOV, mem, 2, x86.DX)  })
                    case .STORE32: emit_x86(gen, { x86.inst_m_r(.MOV, mem, 4, x86.EDX) })
                    case .STORE_PTR_TO,
                         .STORE64: emit_x86(gen, { x86.inst_m_r(.MOV, mem, 8, x86.RDX) })
                    }
                    release(&a, ptr)
                    release(&a, val)

                case .CAST_INT,.CAST_PTR,.CAST_BOOL,.CAST_ADDR:
                    // WHAT DID YOU THINK x86 Machine Code WAS GONNA GIVE U A TYPE ERROR?

                case .DEBUG_STOP: 
                    assert(false, "checker let the forbidden word thru")

                case .PRINT:
                    id := pop_from(&a)
                    push_into(gen, &a, id, x86.RSI)
                    release(&a, id)
                    whoops_spill_all(gen, &a)
                    emit_x86(gen, {
                        x86.inst_r_r(.MOV, x86.RDI, x86_JIT),
                        x86.inst_m(.CALL, x86_jit_field(offset_of(x86_Jit, print)), 8)
                    })

                case .ARGC, .ARGV, 
                     .ENVP:
                    offset: uintptr
                    #partial switch intrinsic {
                    case .ARGC: offset = offset_of(x86_Jit, argc)
                    case .ARGV: offset = offset_of(x86_Jit, argv)
                    case .ENVP: offset = offset_of(x86_Jit, envp)
                    }
                    _,reg := back_stack_value(gen, &a)
                    emit_x86(gen, { x86.inst_r_m(.MOV, reg, x86_jit_field(offset), 8) })

                case .SYSCALL0,.SYSCALL1,.SYSCALL2,.SYSCALL3,.SYSCALL4,.SYSCALL5,.SYSCALL6:
                    n := int(intrinsic) - int(Intrinsic.SYSCALL0)
                    number := pop_from(&a)
                    push_into(gen, &a, number, x86.RDX)
                    release(&a, number)
                    for i in 0..<n {
                        id := pop_from(&a)
                        push_into(gen, &a, id, x86.RAX)
                        put_into_call_slot(gen, &a, i, x86.RAX)
                        release(&a, id)
                    }

                    whoops_spill_all(gen, &a)
                    emit_x86(gen, {
                        x86.inst_r_r(.MOV, x86.RDI, x86_JIT),
                        x86.inst_r_r(.MOV, x86.RSI, x86.RDX),
                    })
                    if n > 0 {
                        emit_x86(gen, { x86.inst_r_m(.LEA, x86.RDX, call_slot(&a, 0), 8) })
                    } else {
                        emit_x86(gen, { x86.inst_r_r(.XOR, x86.EDX, x86.EDX) })
                    }

                    emit_x86(gen, {
                        x86.inst_r_i(.MOV, x86.RCX, i64(n), 8),
                        x86.inst_m(.CALL, x86_jit_field(offset_of(x86_Jit, syscall)), 8)
                    })
                    _, reg := back_stack_value(gen, &a)
                    emit_x86(gen, { x86.inst_r_r(.MOV, reg, x86.RAX) })
                }
            }
        }

        last_op := c.ops[block.end-1]
        #partial switch last_op.kind {
        case .IF,.IFSTAR,.DO,.ELSE,.END_WHILE,.RET:
            //ok
        case: 
            assert(block.successor_count == 1)
            exit_block(gen, &a)
        }
    }

    spill_slots := a.next_spill * 8
    home_slots := a.home_slots * 8
    call_slots := a.call_slots * 8
    frame_bytes := a.local_frame_bytes + 8 + spill_slots + home_slots + call_slots

    frame_bytes = (frame_bytes + 15) & ~int(15)
    assert(frame_bytes <= 0x7fffffff)
    gen.buffer[frame_patch] = x86.inst_r_i(.SUB, x86.RSP, i64(frame_bytes), 4)

    Register_Allocator :: struct {
        stack: [dynamic]Ref_Id,
        bindings: [dynamic]Ref_Id,
        values: [dynamic]Ref_Count,

        local_frame_bytes: int,

        owners: map[x86.Register]Ref_Id,
        spills: map[Ref_Id]int,
        free_spills: [dynamic]int,
        next_spill,home_slots,call_slots: int,
    }

    REGISTER_POOL :: [?]x86.Register {
        x86.RCX,
        x86.R8,
        x86.R9,
        x86.R10,
        x86.R11,
    }

    Ref_Id :: distinct int

    Ref_Count :: struct {
        loc: x86.Operand,
        count: int,
    }

    alloc_reg :: proc(gen: ^x86_Generator, a: ^Register_Allocator, owner: Ref_Id) -> x86.Register {
        for reg in REGISTER_POOL {
            if _,occupied := a.owners[reg]; !occupied {
                a.owners[reg] = owner
                return reg
            }
        }
        stolen := choose_victim(a)
        spill(gen, a, stolen)
        a.owners[stolen] = owner
        return stolen
    }

    choose_victim :: proc(a: ^Register_Allocator) -> x86.Register {
        for reg in REGISTER_POOL {
            if _,occupied := a.owners[reg]; occupied {
                return reg
            }
        }
        unreachable()
    }

    spill :: proc(gen: ^x86_Generator, a: ^Register_Allocator, reg: x86.Register) {
        victim, occupied := a.owners[reg]
        assert(occupied)

        slot, found := a.spills[victim]
        if !found {
            slot = alloc_spill_slot(a)
            a.spills[victim] = slot
        }
        mem := x86.mem_base_disp(x86.RBP, -i32(slot))
        emit_x86(gen, { x86.inst_m_r(.MOV, mem, 8, reg) })
        a.values[int(victim)].loc = x86.op_mem(mem, 8)
        delete_key(&a.owners, reg)
    }

    spill_offset :: proc(a: ^Register_Allocator, index: int) -> int {
        home_slots := a.home_slots * 8
        call_slots := a.call_slots * 8
        return a.local_frame_bytes + 8 + home_slots + call_slots + (index + 1) * 8
    }

    alloc_spill_slot :: proc(a: ^Register_Allocator) -> int {
        if len(a.free_spills) > 0 {
            return pop(&a.free_spills)
        }
        slot := spill_offset(a, a.next_spill) 
        a.next_spill += 1
        return slot
    }

    // The `Whoops Spill All` (WSA) Calling Convention®™©
    whoops_spill_all :: proc(gen: ^x86_Generator, a: ^Register_Allocator) {
        for reg in REGISTER_POOL {
            if _,occupied := a.owners[reg]; occupied {
                spill(gen, a, reg)
            }
        }
    }

    release :: proc(a: ^Register_Allocator, id: Ref_Id) {
        value := &a.values[int(id)]
        assert(value.count > 0)
        value.count -= 1

        if value.count != 0 {
            return
        }

        if value.loc.kind == .REGISTER {
            owner, occupied := a.owners[value.loc.reg]
            if occupied && owner == id {
                delete_key(&a.owners, value.loc.reg)
            }
        }

        slot, spilled := a.spills[id]
        if spilled {
            append(&a.free_spills, slot)
            delete_key(&a.spills, id)
        }
    }

    alloc_home :: proc(a: ^Register_Allocator, index: int) -> x86.Memory {
        assert(index >= 0 && index < a.home_slots)
        offset := a.local_frame_bytes + 8 + (index + 1) * 8
        return x86.mem_base_disp(x86.RBP, -i32(offset))
    }

    enter_block :: proc(a: ^Register_Allocator, block: Basic_Block) {
        clear(&a.stack)
        clear(&a.bindings)
        clear(&a.values)
        clear(&a.owners)
        clear(&a.spills)
        clear(&a.free_spills)

        for i in 0..<a.next_spill {
            append(&a.free_spills, spill_offset(a, i))
        }

        for i in 0..<block.stack.count {
            id := Ref_Id(len(a.values))
            append(&a.values, Ref_Count { x86.op_mem(alloc_home(a, i), 8), 1 })
            append(&a.stack, id)
        }

        for i in 0..<block.bindings.count {
            id := Ref_Id(len(a.values))
            slot := block.stack.count + i
            append(&a.values, Ref_Count { x86.op_mem(alloc_home(a, slot), 8), 1 })
            append(&a.bindings, id)
        }
    }

    exit_block :: proc(gen: ^x86_Generator, a: ^Register_Allocator) {
        n := len(a.stack) + len(a.bindings)
        assert(n <= a.home_slots)
        already_home := true

        for id, i in a.stack {
            loc := a.values[int(id)].loc
            if loc.kind != .MEMORY || loc.mem != alloc_home(a, i) {
                already_home = false
                break
            }
        }

        if already_home {
            for id, i in a.bindings {
                loc := a.values[int(id)].loc
                slot := len(a.stack) + i
                if loc.kind != .MEMORY || loc.mem != alloc_home(a, slot) {
                    already_home = false
                }
            }
        }

        if already_home {
            return
        }

        for id in a.stack {
            push_into(gen, a, id, x86.RAX)
            emit_x86(gen, { x86.inst_r(.PUSH, x86.RAX) })
        }
        for id in a.bindings {
            push_into(gen, a, id, x86.RAX)
            emit_x86(gen, { x86.inst_r(.PUSH, x86.RAX) })
        }
        for i := n; i > 0; i -= 1 {
            emit_x86(gen, { x86.inst_m(.POP, alloc_home(a, i-1), 8) })
        }
    }

// END OF `lower_proc_to_x86`
}

emit_x86_binop :: proc(gen: ^x86_Generator, intrinsic: Intrinsic, dest: x86.Register, rhs: x86.Operand) {
    mnemonic: x86.Mnemonic

    #partial switch intrinsic {
    case .PLUS:  mnemonic = .ADD
    case .MINUS: mnemonic = .SUB
    case .MUL:   mnemonic = .IMUL
    case .OR:    mnemonic = .OR
    case .AND:   mnemonic = .AND

    // just needs to work on my machine...
    case .SHL, .SHR:
        mnemonic: x86.Mnemonic
        if intrinsic == .SHL {
            mnemonic = .SHLX
        } else {
            mnemonic = .SHRX
        }

        if rhs.kind == .REGISTER {
            emit_x86(gen, { x86.inst_r_r_r(mnemonic, dest, dest, rhs.reg) })
        } else if rhs.kind == .MEMORY {
            emit_x86(gen, { 
                x86.inst_r_m(.MOV, x86.RDX, rhs.mem, 8), 
                x86.inst_r_r_r(mnemonic, dest, dest, x86.RDX),
            })
        } else {
            assert(false, "unknown shift count location")
        }
        return

    case .MAX:
        if rhs.kind == .REGISTER {
            emit_x86(gen, {
                x86.inst_r_r(.CMP, dest, rhs.reg),
                x86.inst_r_r(.CMOVL, dest, rhs.reg),
            })
        } else {
            assert(rhs.kind == .MEMORY)
            emit_x86(gen, {
                x86.inst_r_m(.CMP, dest, rhs.mem, 8),
                x86.inst_r_m(.CMOVL, dest, rhs.mem, 8),
            })
        }
        return

    case:
        assert(false, "unknown simple binary intrinsic")
        return
    }

    #partial switch rhs.kind {
    case .REGISTER:
        emit_x86(gen, {
            x86.inst_r_r(mnemonic, dest, rhs.reg)
        })
    case .MEMORY:
        emit_x86(gen, {
            x86.inst_r_m(mnemonic, dest, rhs.mem, 8)
        })
    case:
        assert(false, "unknown rhs location")
    }
}

emit_x86 :: proc(gen: ^x86_Generator, insts: []x86.Instruction) {
    for inst in insts {
        append(&gen.buffer, inst)
    }
}

x86_jit_field :: proc(offset: uintptr) -> x86.Memory {
    assert(offset <= 0x7fffffff)
    return x86.mem_base_disp(x86_JIT, i32(offset))
}

assemble_x86 :: proc(gen: ^x86_Generator, disasm := false) {
    overshoot := len(gen.buffer)*15
    gen.code_buffer = make([]u8, overshoot, gen.allocator)
    relocs: [dynamic]x86.Relocation
    errs: [dynamic]x86.Error
    defer {
        delete(relocs)
        delete(errs)
    }

    n, ok := x86.encode(gen.buffer[:], gen.labels[:], gen.code_buffer[:], &relocs, &errs)
    if !ok {
        fmt.printf("[FAIL]: to `encode` (errors=%v)\n", errs) 
        assert(false)
    }
    gen.code_buffer = gen.code_buffer[:n]
 
    // SHAMELESSLY DECODE THE INSTRUCTIONS WE ALREADY KNEW FOR DEBUGGING (or other use)
    if disasm {
        temp_a := context.allocator
        context.allocator = gen.allocator
        defer context.allocator = temp_a

        decoded_insts: [dynamic]x86.Instruction
        decoded_info: [dynamic]x86.Instruction_Info
        decoded_labels: [dynamic]isa.Label_Definition
        decoded_errors: [dynamic]isa.Error
        tokens: [dynamic]isa.Token
        _,ok = x86.decode(
            gen.code_buffer[:n], 
            nil, 
            &decoded_insts, 
            &decoded_info, 
            &decoded_labels, 
            &decoded_errors
        )
        assert(ok)

        myasm := x86.aprint(decoded_insts[:], decoded_info[:], decoded_labels[:], &tokens)
        print_highlighted_x86(&gen.temp_asm, myasm, tokens[:])
    }

    assert(len(relocs) == 0, "unresolved JIT relocations")
}

print_highlighted_x86 :: proc(b: ^strings.Builder, text: string, tokens: []x86.Token) {
	if len(tokens) == 0 {
		fmt.sbprintf(b, "%s", text)
		return
	}

	// Color codes for each token kind
	MNEMONIC_COLOR    :: "\x1b[38;5;141m" // Purple
	REGISTER_COLOR    :: "\x1b[38;5;81m"  // Cyan
	IMMEDIATE_COLOR   :: "\x1b[38;5;180m" // Orange/tan
	LABEL_DEF_COLOR   :: "\x1b[38;5;215m" // Gold
	LABEL_REF_COLOR   :: "\x1b[38;5;215m" // Gold
	MEMORY_COLOR      :: "\x1b[38;5;245m" // Gray
	BRACKET_COLOR     :: "\x1b[38;5;250m" // Light gray
	PUNCTUATION_COLOR :: "\x1b[38;5;245m" // Gray
    
    RESET   :: "\x1b[0m"

	pos := 0
	for tok in tokens {
		start := int(tok.offset)
		end := start + int(tok.length)

		// Skip tokens beyond our trimmed text
		if start >= len(text) { break }
		if end > len(text) { end = len(text) }

		// Print any gap before this token (shouldn't happen normally)
		if pos < start {
			fmt.sbprintf(b, "%s", text[pos:start])
		}

		// Print token with appropriate color
		#partial switch tok.kind {
		case .MNEMONIC:
			fmt.sbprintf(b, "%s%s%s", MNEMONIC_COLOR, text[start:end], RESET)
		case .REGISTER:
			fmt.sbprintf(b, "%s%s%s", REGISTER_COLOR, text[start:end], RESET)
		case .IMMEDIATE, .MEMORY_DISP, .MEMORY_SCALE:
			fmt.sbprintf(b, "%s%s%s", IMMEDIATE_COLOR, text[start:end], RESET)
		case .LABEL_DEF:
			fmt.sbprintf(b, "%s%s%s", LABEL_DEF_COLOR, text[start:end], RESET)
		case .LABEL_REF:
			fmt.sbprintf(b, "%s%s%s", LABEL_REF_COLOR, text[start:end], RESET)
		case .MEMORY_BRACKET:
			fmt.sbprintf(b, "%s%s%s", BRACKET_COLOR, text[start:end], RESET)
		case .MEMORY_OPERATOR:
			fmt.sbprintf(b, "%s%s%s", MEMORY_COLOR, text[start:end], RESET)
		case .PUNCTUATION:
			fmt.sbprintf(b, "%s%s%s", PUNCTUATION_COLOR, text[start:end], RESET)
		case:
			// Whitespace, newlines, etc - print as-is
			fmt.sbprintf(b, "%s", text[start:end])
		}
		pos = end
	}

	// Print any remaining text
	if pos < len(text) {
		fmt.sbprintf(b, "%s", text[pos:])
	}
}
