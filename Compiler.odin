
package porth

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"

Compiler :: struct {
    current_proc,iota: int,
    include_paths: []string,
    includes: map[string]bool, // true = ACTIVE, false = DONE
    ops: [dynamic]Op,
    procs: [dynamic]Proc,
    blocc_stack: [dynamic]Blocc,
    strlits: [dynamic]string,

    consts: map[string]Const,
    global_vars,local_vars: map[string]Var,
    global_mems,local_mems: map[string]Memory,
    global_mem_size,local_mem_size: u64,

    bindings: [dynamic]Token,

    labels: [dynamic]Label_Def,
    relocs: [dynamic]Reloc,

    intrinsics: map[string]Intrinsic,

    allocator: runtime.Allocator,
}

Blocc :: struct /* get blocc'd on, son! */ {
    kind: Op_Kind,
    ip: int,
    begin,end: Label,
}

Label :: distinct int

Label_Def :: struct {
    ip: int,
    defined: bool,
}

Reloc :: struct {
    ip: int,
    target: Label,
}

// NOTE: do NOT actually pass a `^Compiler` or else BAD THINGS WILL HAPPEN!!
init_compiler :: proc(c: ^Compiler, allocator := context.allocator) {
    c.allocator = allocator
    c.current_proc = -1
    c.includes = make(map[string]bool, allocator)
    c.ops = make([dynamic]Op, allocator)
    c.procs = make([dynamic]Proc, allocator)
    c.blocc_stack = make([dynamic]Blocc, allocator)
    c.strlits = make([dynamic]string, allocator)

    c.consts = make(map[string]Const, allocator)
    c.global_vars = make(map[string]Var, allocator)
    c.local_vars = make(map[string]Var, allocator)
    c.global_mems = make(map[string]Memory, allocator)
    c.local_mems = make(map[string]Memory, allocator)

    c.bindings = make([dynamic]Token, allocator)

    c.labels = make([dynamic]Label_Def, allocator)
    c.relocs = make([dynamic]Reloc, allocator)

    c.intrinsics = make(map[string]Intrinsic, allocator)
    for kind in Intrinsic {
        c.intrinsics[INTRINSICS[kind]] = kind
    }

    checker := cast(^Checker) c
    checker.queue = make([dynamic]int, allocator)
}

label_forward :: proc(c: ^Compiler) -> Label {
    result := Label(len(c.labels))
    append(&c.labels, Label_Def{})
    return result
}

label_set :: proc(c: ^Compiler, id: Label) {
    i := int(id)
    assert(i>=0 && i < len(c.labels))
    assert(!c.labels[i].defined, "label redefinition")
    c.labels[i] = Label_Def {
        ip = len(c.ops),
        defined = true
    }
}

label_here :: proc(c: ^Compiler) -> Label {
    result := label_forward(c)
    label_set(c, result)
    return result
}

emit_rel :: proc(c: ^Compiler, kind: Op_Kind, target: Label, token: Token) {
    ip := emit(c, kind, 0, token)
    reloc: Reloc
    reloc.ip = ip
    reloc.target = target
    append(&c.relocs, reloc)
}

link :: proc(c: ^Compiler) {
    for reloc in c.relocs {
        id := int(reloc.target)
        assert(id >= 0 && id < len(c.labels))
        def := c.labels[id]
        assert(def.defined, "unresolved label")
        source := reloc.ip
        target := def.ip
        op := &c.ops[source]

        #partial switch op.kind {
        case .IF, .IFSTAR, .ELSE, .DO, .WHILE:
            assert(target > source)
            op.operand = u64(target - source)
        case .END_WHILE:
            assert(target < source)
            op.operand = u64(source - target)
        case:
            assert(false, "invalid relocation opcode")
        }
    }
}

emit :: proc(c: ^Compiler, kind: Op_Kind, operand: u64, token: Token) -> int {
    ip := len(c.ops)
    op: Op
    op.kind = kind
    op.operand = operand
    op.token = token
    append(&c.ops, op)
    return ip
}

// NOTE: `include` argument only to be passed within `compile_tokens_into_ops`
// API expects `include.kind == .INVALID` thanks to Odin zero-init!
compile_file_into_ops :: proc(c: ^Compiler, path: string, include := Token{}) -> bool {
    path := path
    found := os.exists(path)

    if include.kind == .INVALID {
        found = os.exists(path)
    } else if filepath.is_abs(path) {
        found = os.exists(path)
    } else {
        for base in c.include_paths {
            joined,_ := filepath.join({base, path}, c.allocator)
            if os.exists(joined) {
                found = true
                path = joined
                break
            }
        }
    }

    if !found {
        if include.kind != .INVALID {
            bad_token(c, include, "nonexistent file `%s`", path)
        } else {
            log.errorf("nonexistent file `%s`", path)
        }
        return false
    }

    absolute,_ := filepath.abs(path, c.allocator) 
    path,_ = filepath.clean(absolute, c.allocator)

    if include.kind != .INVALID {
        if active, found := c.includes[path]; found {
            if active {
                bad_token(c, include, "cyclic include of file `%s`", path)
                return false
            }
            return true
        }
    }
    
    contents,err := os.read_entire_file(path, c.allocator)
    if err != nil {
        log.errorf("otherwise couldnt open file `%s`", path)
        return false
    }
    source := cast(string) contents

    // POWER MOVE: recursive `include` token stream swap using the *call stack*
    lexer: Lexer
    init_lexer(&lexer, path, source, c.allocator)
    lex(source, &lexer)
    c.includes[path] = true
    ok := compile_tokens_into_ops(c, lexer.tokens[:])
    c.includes[path] = false
    // toplevel compiler invokation 
    if ok && include.kind == .INVALID && len(c.blocc_stack) != 0 {
        log.errorf("unclosed block at EOF of `%s`", relative_path(path))
        return false
    }
    return ok
}

compile_tokens_into_ops :: proc(c: ^Compiler, tokens: []Token) -> bool {

    next :: proc(tokens: []Token, index: ^int) -> Token {
        if index^ >= len(tokens) {
            return Token { kind=.EOF }
        }
        token := tokens[index^]
        index^ += 1
        return token
    }

    peek :: proc(tokens: []Token, index: ^int) -> Token {
        if index^ >= len(tokens) {
            return Token { kind = .EOF }
        }
        return tokens[index^]
    }

    expect :: proc(tokens: []Token, index: ^int, kind: Token_Kind) -> (Token, bool) {
        token := next(tokens, index)
        return token, token.kind == kind
    }

    index: int
    for {
        token := next(tokens, &index)
        if c.current_proc == -1 {
            #partial switch token.kind {
            case .INT,.CHAR,.STR,.CSTR,.WORD,.IF,.IFSTAR,.ELSE,.WHILE,.DO,
                 .LET,.PEEK,.HERE,.ADDR_OF,.CALL_LIKE,.CAST:
                bad_token(c, token, "not allowed at toplevel")
                return false
            }
        }

        #partial switch token.kind {
        case .EOF:
            return true

        case .INVALID:
            bad_token(c, token, "INVALID token (BROTIP: likely either an unclosed string or invalid escape character)")
            return false

        case .INCLUDE:
            path, ok := expect(tokens, &index, .STR)
            if !ok {
                bad_token(c, path, "expected string after `include`")
                return false
            }
            if !compile_file_into_ops(c, path.as_str, token) {
                return false
            }

        case .CONST:
            name, ok := expect(tokens, &index, .WORD)
            if !ok {
                bad_token(c, name, "expected a word to name constant")
                return false
            }
            if name_redef(c, name.text) {
                bad_token(c, name, "redefinition")
                return false
            }

            value: Value
            value, ok = eval_const(c, tokens, &index)
            if !ok {
                return false
            }
            cconst: Const
            cconst.name = name.text
            cconst.token = name
            cconst.type = value.type
            cconst.value = value.value
            c.consts[name.text] = cconst

        case .INT:
            emit(c, .PUSH_INT, u64(token.as_int), token)
        case .CHAR:
            emit(c, .PUSH_INT, u64(token.as_u8), token)
        case .STR,.CSTR:
            id := u64(len(c.strlits))
            append(&c.strlits, token.as_str)
            kind := Op_Kind.PUSH_STR
            if token.kind == .CSTR {
                kind = .PUSH_CSTR
            }
            emit(c, kind, id, token)

        case .WORD:
            /* INTRINSIC? */
            intrinsic, ok := c.intrinsics[token.text]
            if ok {
                emit(c, .INTRINSIC, u64(intrinsic), token)
                continue
            }

            /* BINDING? */
            if depth, ok := binding_lookup(c, token.text); ok {
                emit(c, .PUSH_BIND, depth, token)
                continue
            }

            /* CONSTANT? */
            if cconst, ok := c.consts[token.text]; ok {
                emit(c, .PUSH_INT, cconst.value, token)
                emit(c, .CAST, encode_type(cconst.type), token)
                continue
            }

            /* PROCEDURE? */
            if proc_id, ok := proc_lookup(c, token.text); ok {
                procc := &c.procs[int(proc_id)]
                if procc.inlineable {
                    emit(c, .INLINED, proc_id, token)
                    if !ctrl_c_ctrl_v_proc(c, proc_id, token) {
                        return false
                    }
                    continue
                }
                emit(c, .CALL, proc_id, token)
                continue
            }

            /* LOCAL MEM/VAR? */
            if mem, ok := c.local_mems[token.text]; ok {
                offset := mem.offset + u64(len(c.bindings)) * 8
                emit(c, .PUSH_LOCAL_MEM, offset, token)
                continue
            }
            if var, ok := c.local_vars[token.text]; ok {
                offset := var.offset + u64(len(c.bindings)) * 8
                if offset > 0xffffffff  {
                    bad_token(c, token, "MASSIVE local variable operand?")
                    return false
                }
                type := encode_type(var.type) 
                operand := (offset << 32) | type
                emit(c, .PUSH_LOCAL_VAR, operand, token)
                continue
            }

            /* GLOBAL MEM/VAR? */
            if mem, ok := c.global_mems[token.text]; ok {
                emit(c, .PUSH_GLOBAL_MEM, mem.offset, token)
                continue
            }
            if var, ok := c.global_vars[token.text]; ok {
                emit(c, .PUSH_GLOBAL_VAR, u64(var.global_id), token)
                continue
            }

            bad_token(c, token, "unknown word")
            return false

        case .PROC:
            if !introduce_proc(c, tokens, &index, false) {
                return false
            }
        case .INLINE:
            _,ok := expect(tokens, &index, .PROC)
            if !ok {
                bad_token(c, token, "expected word after `inline`")
                return false
            }
            if !introduce_proc(c, tokens, &index, true) {
                return false
            }

        case .RETURN:
            if c.current_proc == -1 {
                bad_token(c, token, "`return` outside a procedure")
                return false
            }
            procc := &c.procs[c.current_proc]
            if procc.inlineable {
                bad_token(c, token, "early return in inline procedure")
                return false
            }
            emit(c, .UNBIND, u64(len(c.bindings)), token)
            emit(c, .RET, 0, token)

        case .IF:
            failed := label_forward(c)
            done := label_forward(c)
            ip := len(c.ops)
            emit_rel(c, .IF, failed, token)
            append(&c.blocc_stack, Blocc {
                kind = .IF,
                ip = ip,
                begin = failed,
                end = done,
            })

        case .ELSE:
            if len(c.blocc_stack) == 0 {
                bad_token(c, token, "unmatched `else`")
                return false
            }
            blocc := &c.blocc_stack[len(c.blocc_stack)-1]
            if !(blocc.kind == .IF || blocc.kind == .IFSTAR) {
                bad_token(c, token, "unmatched `else`")
                return false
            }

            emit_rel(c, .ELSE, blocc.end, token)
            label_set(c, blocc.begin)
            blocc.kind = .ELSE

        case .IFSTAR:
            if len(c.blocc_stack) == 0 {
                bad_token(c, token, "unmatched `if*`")
                return false
            }
            blocc := &c.blocc_stack[len(c.blocc_stack)-1]
            if blocc.kind != .ELSE {
                bad_token(c, token, "unmatched `if*`")
                return false
            }

            failed := label_forward(c)
            emit_rel(c, .IFSTAR, failed, token)
            blocc.kind = .IFSTAR
            blocc.begin = failed

        case .WHILE:
            begin := label_here(c)
            done := label_forward(c)
            emit_rel(c, .WHILE, done, token)
            append(&c.blocc_stack, Blocc {
                kind = .WHILE,
                begin = begin,
                end = done
            })

        case .DO:
            if len(c.blocc_stack) == 0 {
                bad_token(c, token, "unmatched `do`")
                return false
            }
            blocc := &c.blocc_stack[len(c.blocc_stack)-1]
            if blocc.kind != .WHILE {
                bad_token(c, token, "unmatched `do`")
                return false
            }

            emit_rel(c, .DO, blocc.end, token)
            blocc.kind = .DO

        case .MEMORY:
            name, ok := expect(tokens, &index, .WORD)
            if !ok {
                bad_token(c, name, "expected memory name")
                return false
            }
            if name_redef(c, name.text) {
                bad_token(c, name, "redefinition")
                return false
            }

            value: Value
            value, ok = eval_const(c, tokens, &index)
            if !ok {
                return false
            }
            if value.type != (Type { kind = .INT }) {
                bad_token(c, name, "memory size must be an `int`")
                return false
            }

            size := transmute(i64) value.value
            if size < 0 || value.value > max(u64) - 7 {
                bad_token(c, name, "invalid memory size")
                return false
            }

            aligned := ((value.value + 7) / 8) * 8
            mem: Memory
            mem.name = name.text
            mem.token = name

            if c.current_proc == -1 {
                if aligned > max(u64) - c.global_mem_size {
                    bad_token(c, name, "MASSIVE global memory")
                    return false
                }
                mem.offset = c.global_mem_size
                c.global_mem_size += aligned
                c.global_mems[name.text] = mem
            } else {
                procc := &c.procs[c.current_proc]
                if procc.inlineable {
                    bad_token(c, name, "local memory is not allowed in inline procedures")
                    return false
                }
                if aligned > max(u64) - c.local_mem_size {
                    bad_token(c, name, "MASSIVE local memory")
                    return false
                }
                mem.offset = c.local_mem_size
                c.local_mem_size += aligned
                c.local_mems[name.text] = mem
            }

        case .VAR:
            name, ok := expect(tokens, &index, .WORD)
            if !ok {
                bad_token(c, name, "expected variable name")
                return false
            }
            if name_redef(c, name.text) {
                bad_token(c, name, "redefinition")
                return false
            }

            type: Type
            type,ok = parse_type(c, tokens, &index)
            if !ok {
                return false
            }
            var: Var
            var.name = name.text
            var.token = name
            var.type = type

            if c.current_proc == -1 {
                var.offset = c.global_mem_size
                var.global_id = len(c.global_vars)
                c.global_mem_size += 8
                c.global_vars[name.text] = var
            } else {
                // original Porth does allow local var in inline proc
                // but I am like 69% sure that is a bug
                procc := &c.procs[c.current_proc]
                if procc.inlineable {
                    bad_token(c, name, "local variables not allowed in inline procedures")
                    return false
                }

                var.offset = c.local_mem_size
                var.global_id = -1
                c.local_mem_size += 8
                c.local_vars[name.text] = var
            }

        // shoutout to my homies `LET` and `PEEK`
        case .LET,.PEEK:
            count, ok := parse_bind_list(c, tokens, &index)
            if !ok {
                return false
            }
            kind := Op_Kind.BIND_LET
            if token.kind == .PEEK do kind = Op_Kind.BIND_PEEK
            ip := emit(c, kind, u64(count), token)
            append(&c.blocc_stack, Blocc {
                kind = kind,
                ip = ip,
            })

        case .END:
            if len(c.blocc_stack) == 0 {
                bad_token(c, token, "unmatched `end`")
                return false
            }

            blocc := pop(&c.blocc_stack)
            #partial switch blocc.kind {
            case .PREP_PROC:
                finish_proc(c, blocc, token)

            case .IF,.IFSTAR:
                label_set(c, blocc.begin)
                label_set(c, blocc.end)
                emit(c, .END_IF, 0, token)
            case .ELSE:
                label_set(c, blocc.end)
                emit(c, .END_IF, 0, token)
            case .DO:
                emit_rel(c, .END_WHILE, blocc.begin, token)
                label_set(c, blocc.end)
                
            case .BIND_LET,.BIND_PEEK:
                count := int(c.ops[blocc.ip].operand)
                assert(count <= len(c.bindings))
                emit(c, .UNBIND, u64(count), token)
                for _ in 0..<count {
                    _= pop(&c.bindings)
                }

            case:
                bad_token(c, token, "invalid block closed by `end`")
                return false
            }

        case .ADDR_OF,.CALL_LIKE:
            name, ok := expect(tokens, &index, .WORD)
            if !ok {
                bad_token(c, name, "expected procedure name after `%s`", token.text)
                return false
            }
            proc_id, found := proc_lookup(c, name.text)
            if !found {
                bad_token(c, name, "nonexistant procedure `%s`", name.text)
                return false
            }
            kind := Op_Kind.PUSH_ADDR_OF
            if token.kind == .CALL_LIKE {
                kind = .CALL_LIKE
            }
            emit(c, kind, proc_id, token)

        case .CAST:
            type, ok := parse_type(c, tokens, &index)
            if !ok {
                return false
            }
            emit(c, .CAST, encode_type(type), token)

        case .ASSERT:
            message, ok := expect(tokens, &index, .STR)
            if !ok {
                bad_token(c, message, "expected assertion message string")
                return false
            }
            value: Value
            value, ok = eval_const(c, tokens, &index)
            if !ok {
                return false
            }
            if value.type != (Type { kind = .BOOL }) {
                bad_token(c, token, "compile-time assertion requires `bool`")
                return false
            }
            if value.value == 0 {
                bad_token(c, token, "\x1b[31mstatic assertion failed:\x1b[0m %s", 
                    message.as_str
                )
                return false
            }

        case .HERE:
            location := fmt.aprintf("%s:%d:%d", 
                relative_path(token.file_path),
                token.start.line,
                token.start.column,
                allocator = c.allocator
            )
            id := u64(len(c.strlits))
            append(&c.strlits, location)
            emit(c, .PUSH_STR, id, token)

        case:
            bad_token(c, token, "unexpected token while compiling: [%v]", token.kind)
            return false
        }
    }

    // NOTE: maybe this should return token of the original definition?
    name_redef :: proc(c: ^Compiler, name: string) -> bool {
        if name in c.intrinsics || name in c.consts {
            return true
        }
        for procc in c.procs {
            if procc.name == name {
                return true
            }
        }
        if name in c.local_vars || name in c.local_mems {
            return true
        }
        if c.current_proc == -1 {
            if name in c.global_vars || name in c.global_mems {
                return true
            }
        }
        return false
    }

    binding_lookup :: proc(c: ^Compiler, name: string) -> (depth: u64, found: bool) {
        for i := len(c.bindings)-1; i >= 0; i -= 1 {
            if c.bindings[i].text == name {
                return u64(len(c.bindings)-1-i), true
            }
        }
        return 0, false
    }

    proc_lookup :: proc(c: ^Compiler, name: string) -> (id: u64, ok: bool) {
        for procc, i in c.procs {
            if procc.name == name {
                return u64(i), true
            }
        }
        return 0, false
    }

    introduce_proc :: proc(c: ^Compiler, tokens: []Token, index: ^int, inlineable: bool) -> bool {
        if c.current_proc != -1 {
            bad_token(c, tokens[index^ - 1], "nested procedures are disallowed")
            return false
        }
        name, ok := expect(tokens, index, .WORD)
        if !ok {
            bad_token(c, name, "expected word for procedure name but got token: [%v]", 
                name.kind
            )
            return false 
        }
        if name_redef(c, name.text) {
            bad_token(c, name, "redefinition")
            return false 
        }

        ins,outs,parsed := parse_proc_contract(c, tokens, index)
        if !parsed {
            return false
        }

        addr := len(c.ops)
        // get procc'd on, son! 
        procc := Proc {
            name = name.text,
            addr = u64(addr),
            token = name,
            ins = ins,
            outs = outs,
            inlineable = inlineable
        }
        c.current_proc = len(c.procs)
        append(&c.procs, procc)
        emit(c, .PREP_PROC, 0, name)
        append(&c.blocc_stack, Blocc {
            kind = .PREP_PROC,
            ip = addr,
        })
        return true
    }

    parse_proc_contract :: proc(
        c: ^Compiler, tokens: []Token, index: ^int
    ) -> (ins, outs: Type_Stack, ok: bool) {

        current := &ins
        saw_separator := false
        for {
            token := next(tokens, index)
            #partial switch token.kind {
            case .EOF:
                bad_token(c, token, "expected `in` before EOF in procedure contract")
                return ins, outs, false

            case .IN:
                return ins,outs,true
            case .BIKESHEDDER:
                if saw_separator {
                    bad_token(c, token, "repeated `--` in procedure contract")
                    return ins, outs, false
                }
                saw_separator = true
                current = &outs

            case .WORD:
                // prefer not to use `parse_type` here...
                // because it feels better to rearrange it like so for procedure contracts
                if token.text == "ptr-to" {
                    if current.top == nil {
                        bad_token(c, token, "`ptr-to` has no type associated with")
                        return ins, outs, false
                    }
                    current.top.type.indirection += 1
                    continue
                }
                kind: Type_Kind
                switch token.text {
                case "int":  kind = .INT
                case "ptr":  kind = .PTR
                case "bool": kind = .BOOL
                case "addr": kind = .ADDR
                case:
                    bad_token(c, token, "unknown type in procedure contract")
                    return ins, outs, false
                }

                frame := new(Type_Frame, c.allocator)
                frame^ = Type_Frame {
                    type = Type { kind=kind },
                    token = token,
                    prev = current.top,
                }
                current.top = frame
                current.count += 1

            case:
                bad_token(c, token, "unexpected token [%v] in procedure contract", 
                    token.kind
                )
                return ins, outs, false 
            }
        }
    }

    finish_proc :: proc(c: ^Compiler, blocc: Blocc, token: Token) {
        assert(c.current_proc != -1)
        procc := &c.procs[c.current_proc]
        procc.size = len(c.ops) - blocc.ip - 1
        frame_size := c.local_mem_size
        c.ops[blocc.ip].operand = frame_size
        emit(c, .RET, frame_size, token)

        for ip in blocc.ip+1 ..< len(c.ops) {
            if c.ops[ip].kind == .RET {
                c.ops[ip].operand = frame_size
            }
        }

        c.current_proc = -1
        c.local_mem_size = 0
        clear(&c.local_mems)
        clear(&c.local_vars)
    }

    ctrl_c_ctrl_v_proc :: proc(c: ^Compiler, proc_id: u64, token: Token) -> bool {
        procc := c.procs[int(proc_id)]
        if c.current_proc == int(proc_id) {
            bad_token(c, token, "recursive inline procedure")
            return false
        }

        /* so basically we select everything here

           PREP_PROC
           body <------------ SELECT THIS
           RET

           and copy-paste it
        */
        src_begin := int(procc.addr) + 1
        src_end := src_begin + procc.size
        dest_begin := len(c.ops)
        for src in src_begin..<src_end {
            append(&c.ops, c.ops[src])
        }

        // patch control-flow like cavemen
        original_reloc_count := len(c.relocs)
        for i in 0..<original_reloc_count {
            reloc := c.relocs[i]
            if reloc.ip < src_begin || reloc.ip >= src_end {
                continue
            }
            old_target := c.labels[int(reloc.target)]
            assert(old_target.defined)
            assert(old_target.ip >= src_begin && old_target.ip <= src_end)

            new_source := dest_begin + (reloc.ip - src_begin)
            new_target := dest_begin + (old_target.ip - src_begin)
            label := label_forward(c)
            c.labels[int(label)] = Label_Def { new_target, true }
            append(&c.relocs, Reloc { new_source, label })
        }
        return true
    }

    parse_bind_list :: proc(c: ^Compiler, tokens: []Token, index: ^int) -> (int, bool) {
        first := len(c.bindings)
        read_names: for {
            token := next(tokens, index)
            #partial switch token.kind {
            case .IN:
                break read_names

            case .WORD:
                append(&c.bindings, token)

            case .EOF:
                bad_token(c, token, "expected `in` after binding names")
                return 0, false

            case:
                bad_token(c, token, "expected a binding name or `in`, but got token: [%v]",
                    token.kind,
                )
                return 0, false
            }
        }

        lo, hi := first, len(c.bindings)-1
        for lo < hi {
            c.bindings[lo], c.bindings[hi] = c.bindings[hi], c.bindings[lo]
            lo += 1
            hi -= 1
        }
        return len(c.bindings) - first, true
    }

    parse_type :: proc(c: ^Compiler, tokens: []Token, index: ^int) -> (Type, bool) {
        first := next(tokens, index)
        if first.kind != .WORD {
            bad_token(c, first, "unknown type for `cast`")
            return Type{}, false 
        }

        type: Type
        switch first.text {
        case "int":  type.kind = .INT
        case "ptr":  type.kind = .PTR
        case "bool": type.kind = .BOOL
        case "addr": type.kind = .ADDR
        case: 
            bad_token(c, first, "unknown type for `cast`")
            return Type{}, false 
        }

        token: Token
        loop: for {
            token = next(tokens, index)
            #partial switch token.kind {
            case .END:
                return type, true
            case .WORD:
                if token.text != "ptr-to" {
                    break loop
                }
                type.indirection += 1
            case:
                break loop
            }
        }

        bad_token(c, token, "unexpected token [%v] in type", token.kind)
        return Type{}, false
    }

    encode_type :: proc(type: Type) -> u64 {
        assert(type.indirection >= 0)
        return u64(type.kind) | (u64(type.indirection) << 8)
    }

    /* CONST EVALUATOR (believe me, this is all that need to be done for const evaluation) */
    Value :: struct {
        type: Type,
        value: u64,
    }
    eval_const :: proc(c: ^Compiler, tokens: []Token, index: ^int) -> (Value, bool) {
        stack := make([dynamic]Value, c.allocator)
        defer delete(stack)

        for {
            token := next(tokens, index)
            #partial switch token.kind {
            case .EOF:
                bad_token(c, token, "reached EOF while evaluating a `const`")
                return Value{}, false

            case .END:
                if len(stack) != 1 {
                    bad_token(c, token, "expected ONE result while evaluating `const`, got %d", 
                        len(stack)
                    )
                    return Value{}, false
                }
                return stack[0], true

            case .INT:
                append(&stack, Value { INT_TYPE, u64(token.as_int) })
            case .CHAR:
                append(&stack, Value { INT_TYPE, u64(token.as_u8) })

            case .ADDR_OF:
                name := next(tokens, index)
                if name.kind != .WORD {
                    bad_token(c, name, "expected word after addr-of")
                    return Value{}, false 
                }

                proc_id, ok := proc_lookup(c, name.text)
                if !ok {
                    bad_token(c, name, "nonexistant procedure")
                    return Value{}, false
                }
                append(&stack, Value { Type{kind = .ADDR}, proc_id })

            case .OFFSET:
                if len(stack) < 1 {
                    bad_token(c, token, "expected value on stack for `offset`")
                    return Value{}, false 
                }
                delta := pop(&stack)
                previous := c.iota
                c.iota += int(transmute(i64) delta.value)
                append(&stack, Value { INT_TYPE, u64(previous) })

            case .RESET:
                append(&stack, Value { INT_TYPE, u64(c.iota) })
                c.iota = 0

            case .CAST:
                if len(stack) < 1 {
                    bad_token(c, token, "stack underflow while evaluating a `const`", )
                    return Value{}, false
                }
                type, ok := parse_type(c, tokens, index)
                if !ok {
                    return Value{}, false
                }
                stack[len(stack)-1].type = type

            // yeesh...
            case .WORD:
                instr, found := c.intrinsics[token.text]
                if !found {
                    cconst,found_const := c.consts[token.text]
                    if found_const {
                        append(&stack, Value { cconst.type, cconst.value })
                        continue
                    } else {
                        bad_token(c, token, "unknown word while evaluating a `const`")
                        return Value{}, false
                    }
                }

                if len(stack) < 1 {
                    bad_token(c, token, "stack underflow while evaluating a `const`")
                    return Value{}, false
                }
                #partial switch instr {
                case .DROP:
                    pop(&stack)

                case .CAST_INT, .CAST_PTR, .CAST_BOOL, .CAST_ADDR:
                    type: Type 
                    #partial switch instr {
                    case .CAST_INT:  type.kind = .INT
                    case .CAST_PTR:  type.kind = .PTR
                    case .CAST_BOOL: type.kind = .BOOL
                    case .CAST_ADDR: type.kind = .ADDR
                    }
                    stack[len(stack)-1].type = type

                case .PLUS, .MINUS, .MUL, .MAX, .EQ, .DIVMOD:
                if len(stack) < 2 {
                    bad_token(c, token, "stack underflow while evaluating a `const`")
                    return Value{}, false
                }
                rhs := pop(&stack)
                lhs := pop(&stack)
                result := Value { type = INT_TYPE }
                #partial switch instr {
                case .DIVMOD:
                    if rhs.value == 0 {
                        bad_token(c, token, "division by 0")
                        return Value{}, false
                    }
                    append(&stack, Value { INT_TYPE, lhs.value / rhs.value })
                    append(&stack, Value { INT_TYPE, lhs.value % rhs.value })
                    continue

                case .EQ:
                    result.type.kind = .BOOL
                    if lhs.value == rhs.value {
                        result.value = 1
                    }

                case .PLUS:  result.value = lhs.value + rhs.value
                case .MINUS: result.value = lhs.value - rhs.value
                case .MUL:   result.value = lhs.value * rhs.value
                case .MAX:   
                    a := cast(i64) lhs.value
                    b := cast(i64) rhs.value
                    result.value = cast(u64) max(a, b)
                }
                append(&stack, result)

                case:
                    bad_token(c, token, "unsupported intrinsic while evaluating a `const`")
                    return Value{}, false
                }

            case .INVALID:
                bad_token(c, token, "INVALID token while evaluating a const")
                return Value{}, false
            case:
                bad_token(c, token, "unsupported while evaluating `const` [%v]",
                    token.kind
                )
                return Value{}, false
            }
        }
    }

// end of `compile_tokens`
}
