
package porth

import "base:runtime"
import "core:log"

Checker :: struct {
    #subtype using compiler: Compiler,
    snapshots: []Snapshot,
    queue: [dynamic]int,
    head: int,
}

Snapshot :: struct {
    stack: Type_Stack,
    ret: Type_Stack,
    visited: bool,
}

decode_type :: proc(encoded: u64) -> Type {
    return Type { cast(Type_Kind) (encoded & 0xff), int(encoded >> 8) }
}

push_type :: proc(ch: ^Checker, stack: ^Type_Stack, type: Type, token: Token) {
    frame := new(Type_Frame, ch.allocator)
    frame.type = type
    frame.token = token
    frame.prev = stack.top
    stack.top = frame
    stack.count += 1
}

pop_type :: proc(
    ch: ^Checker, 
    stack: ^Type_Stack, 
    token: Token
) -> (Type, bool) {

    if stack.top == nil {
        bad_token(&ch.compiler, token, "stack underflow during checking")
        return Type{}, false
    }
    frame := stack.top
    stack.top = frame.prev
    stack.count -= 1
    return frame.type, true
}

pop_expected :: proc(
    ch: ^Checker, 
    stack: ^Type_Stack, 
    expected: Type, 
    token: Token
) -> bool {
    
    if stack.top == nil {
        bad_token(&ch.compiler, token, 
            "stack underflow during checking, expected [%v ind:%d]", 
            expected.kind, expected.indirection
        )
        return false
    }
    actual := stack.top
    if actual.type != expected {
        bad_token(&ch.compiler, token, "expected type [%v ind:%d] but got [%v ind:%d]",
            expected.kind, expected.indirection, actual.type.kind, actual.type.indirection
        )
        bad_token(&ch.compiler, actual.token,
            "argument of type [%v ind:%d] produced here",
            actual.type.kind, actual.type.indirection
        )
        return false
    }

    stack.top = actual.prev
    stack.count -= 1
    return true
}

same_type_stack :: proc(a,b: Type_Stack) -> bool {
    if a.count != b.count {
        return false
    }

    x,y := a.top, b.top
    for x != nil {
        assert(y != nil)
        if x.type != y.type {
            return false
        }
        x = x.prev
        y = y.prev
    }
    return true
}

enqueue :: proc(ch: ^Checker, ip: int, snap: Snapshot) -> bool {
    assert(!(ip < 0 || ip >= len(ch.ops)), 
        "compiler is giving bogus control flow")

    old := &ch.snapshots[ip]
    if !old.visited {
        old^ = snap
        old.visited = true
        append(&ch.queue, ip)
        return true
    }

    if !same_type_stack(old.stack, snap.stack) || !same_type_stack(old.ret, snap.ret) {
        bad_token(&ch.compiler, ch.ops[ip].token, 
            "stack is not the same after a branch"
        )
        return false
    }
    return true
}

type_check_program :: proc(ch: ^Checker) -> bool {
    // Kind of a sucky message and this is a sucky place to put it, 
    // but whatever, it'd only happen if you are doing weird embedded thing
    if len(ch.blocc_stack) != 0 {
        log.errorf("unclosed toplevel Porth block")
        return false 
    }

    main: ^Proc
    for i in 0..<len(ch.procs) {
        if ch.procs[i].name == "main" {
            main = &ch.procs[i]
            break
        }
    }
    if main == nil {
        log.errorf("`main` was not provided!")
        return false
    }
    if !(main.ins.count == 0 && main.outs.count == 0) {
        bad_token(&ch.compiler, main.token, 
            "`main` must not accept any inputs nor produce any outputs"
        )
        return false
    }

    ch.snapshots = make([]Snapshot, len(ch.ops), ch.allocator)
    for i in 0..<len(ch.procs) {
        if !type_check_proc(ch, &ch.procs[i]) {
            return false
        }
    }

    return true
}

type_check_proc :: proc(ch: ^Checker, procc: ^Proc) -> bool {
    start := int(procc.addr)
    assert(ch.ops[start].kind == .PREP_PROC)
    clear(&ch.queue)
    ch.head = 0

    initial := Snapshot { stack = procc.ins }
    if !enqueue(ch, start+1, initial) {
        return false
    }

    for ch.head < len(ch.queue) {
        ip := ch.queue[ch.head]
        ch.head += 1
        op := ch.ops[ip]
        snap := ch.snapshots[ip]

        #partial switch op.kind {
        case .IF,.IFSTAR,.DO:
            if !pop_expected(ch, &snap.stack, Type{ kind=.BOOL }, op.token) {
                return false
            }
            // true branch
            if !enqueue(ch, ip+1, snap) {
                return false
            }
            // false branch
            if !enqueue(ch, ip + int(op.operand), snap) {
                return false
            }

        case .ELSE:
            if !enqueue(ch, ip + int(op.operand), snap) {
                return false
            }

        case .END_WHILE:
            if !enqueue(ch, ip - int(op.operand), snap) {
                return false
            }

        case .RET:
            if !same_type_stack(snap.stack, procc.outs) {
                bad_token(&ch.compiler, procc.token, 
                    "procedure does not match contract"
                )
                return false
            }

            if snap.ret.count != 0 {
                bad_token(&ch.compiler, op.token, "unclosed bindings at return")
                return false
            }

        case .INLINED:
            procc := &ch.procs[int(op.operand)]
            stack := snap.stack
            if !check_stack_effect(ch, &stack, procc.ins, procc.outs, op.token) {
                return false
            }
            if !enqueue(ch, ip+1, snap) {
                return false
            }

        case:
            if !check_op(ch, op, &snap) {
                return false
            }
            if !enqueue(ch, ip+1, snap) {
                return false
            }
        }
    }

    return true
}

check_op :: proc(ch: ^Checker, op: Op, snap: ^Snapshot) -> bool {
    stack := &snap.stack
    ret := &snap.ret
    token := op.token

    switch op.kind {
    case .IF,.IFSTAR,.ELSE,.DO,.END_WHILE,.RET,.INLINED:
        assert(false, "highly illegal: control-flow op reached `check_op`")
    case .WHILE,.END_IF,.PREP_PROC:
        // no op

    case .PUSH_INT:     push_type(ch, stack, INT_TYPE, token)
    case .PUSH_BOOL:    push_type(ch, stack, BOOL_TYPE, token)
    case .PUSH_ADDR_OF: push_type(ch, stack, ADDR_TYPE, token)

    case .PUSH_PTR, 
         .PUSH_CSTR,
         .PUSH_LOCAL_MEM,
         .PUSH_GLOBAL_MEM: 
        push_type(ch, stack, PTR_TYPE, token)

    case .PUSH_STR:
        push_type(ch, stack, INT_TYPE, token)
        push_type(ch, stack, PTR_TYPE, token)

    case .PUSH_LOCAL_VAR:
        t := decode_type(op.operand & 0xffffffff)
        t.indirection += 1
        push_type(ch, stack, t, token)

    case .PUSH_GLOBAL_VAR:
        found := false
        for _,var in ch.global_vars {
            if var.global_id == int(op.operand) {
                t := var.type
                t.indirection += 1
                push_type(ch, stack, t, token)
                found = true
                break
            }
        }
        if !found {
            bad_token(&ch.compiler, token, "invalid global variable ID")
            return false
        }

    case .CALL, .CALL_LIKE:
        procc := &ch.procs[int(op.operand)]
        if op.kind == .CALL_LIKE {
            if !pop_expected(ch, stack, ADDR_TYPE, token) {
                return false
            }
        }
        return check_stack_effect(ch, stack, procc.ins, procc.outs, token)

    case .BIND_LET:
        for _ in 0..<int(op.operand) {
            t, ok := pop_type(ch, stack, token)
            if !ok {
                return false
            }
            push_type(ch, ret, t, token)
        }

    case .BIND_PEEK:
        frame := stack.top
        for _ in 0..<int(op.operand) {
            if frame == nil {
                bad_token(&ch.compiler, token, "not enough values for `peek`")
                return false
            }
            push_type(ch, ret, frame.type, token)
            frame = frame.prev
        }

    case .UNBIND:
        for _ in 0..<int(op.operand) {
            _,ok := pop_type(ch, ret, token)
            if !ok {
                return false
            }
        }

    case .PUSH_BIND:
        frame := ret.top
        for _ in 0..<int(op.operand) {
            if frame == nil {
                bad_token(&ch.compiler, token, "invalid binding depth")
                return false
            }
            frame = frame.prev
        }
        if frame == nil {
            bad_token(&ch.compiler, token, "invalid binding depth")
            return false
        }
        push_type(ch, stack, frame.type, token)

    case .CAST:
        _, ok := pop_type(ch, stack, token)
        if !ok {
            return false
        }
        push_type(ch, stack, decode_type(op.operand), token)

    // yeesh, once more
    case .INTRINSIC:
        intrinsic := cast(Intrinsic) op.operand
        switch intrinsic {
        case .PLUS,
             .MINUS,
             .MUL,
             .MAX,
             .SHR,
             .SHL,
             .OR,
             .AND:
            if !pop_expected(ch, stack, INT_TYPE, token) ||
               !pop_expected(ch, stack, INT_TYPE, token) {
                   return false
            }
            push_type(ch, stack, INT_TYPE, token)

        case .EQ,
             .GT,
             .LT,
             .GE,
             .LE,
             .NE:
            if !pop_expected(ch, stack, INT_TYPE, token) ||
               !pop_expected(ch, stack, INT_TYPE, token) {
                   return false
            }
            push_type(ch, stack, BOOL_TYPE, token)

        case .NOT:
            if !pop_expected(ch, stack, INT_TYPE, token) {
                return false
            }
            push_type(ch, stack, INT_TYPE, token)

        case .DIVMOD, .IDIVMOD:
            if !pop_expected(ch, stack, INT_TYPE, token) ||
               !pop_expected(ch, stack, INT_TYPE, token) {
                   return false
            }
            push_type(ch, stack, INT_TYPE, token)
            push_type(ch, stack, INT_TYPE, token)

        case .DUP:
            a, ok := pop_type(ch, stack, token)
            if !ok {
                return false
            }
            push_type(ch, stack, a, token)
            push_type(ch, stack, a, token)

        case .SWAP:
            a, b: Type
            if _a, ok := pop_type(ch, stack, token); ok do a = _a
            else {
                return false
            }
            if _b, ok := pop_type(ch, stack, token); ok do b = _b
            else {
                return false
            }
            push_type(ch, stack, a, token)
            push_type(ch, stack, b, token)

        case .DROP,.PRINT:
            _,ok := pop_type(ch, stack, token)
            return ok

        case .OVER:
            a, b: Type
            if _a, ok := pop_type(ch, stack, token); ok do a = _a
            else {
                return false
            }
            if _b, ok := pop_type(ch, stack, token); ok do b = _b
            else {
                return false
            }
            push_type(ch, stack, b, token)
            push_type(ch, stack, a, token)
            push_type(ch, stack, b, token)

        case .ROT:
            a, b, c: Type
            if _a, ok := pop_type(ch, stack, token); ok do a = _a
            else {
                return false
            }
            if _b, ok := pop_type(ch, stack, token); ok do b = _b
            else {
                return false
            }
            if _c, ok := pop_type(ch, stack, token); ok do c = _c
            else {
                return false
            }
            push_type(ch, stack, b, token)
            push_type(ch, stack, a, token)
            push_type(ch, stack, c, token)

        case .LOAD8, .LOAD16, .LOAD32, .LOAD64:
            if !pop_expected(ch, stack, PTR_TYPE, token) {
                return false
            }
            push_type(ch, stack, INT_TYPE, token)

        case .STORE8, .STORE16, .STORE32, .STORE64:
            if !pop_expected(ch, stack, PTR_TYPE, token) {
                return false
            }
            _, ok := pop_type(ch, stack, token)
            return ok

        case .LOAD_PTR_TO:
            t, ok := pop_type(ch, stack, token)
            if !ok {
                return false
            }
            if t.indirection <= 0 {
                bad_token(&ch.compiler, token, 
                    "you are trying to use `@` on a value that has no indirection"
                )
                return false
            }
            t.indirection -= 1
            push_type(ch, stack, t, token)

        case .STORE_PTR_TO:
            ptr, ok := pop_type(ch, stack, token)
            if !ok {
                return false
            }
            if ptr.indirection <= 0 {
                bad_token(&ch.compiler, token, "`!` requires a pointer-to type")
                return false
            }
            ptr.indirection -= 1
            if !pop_expected(ch, stack, ptr, token) {
                return false
            }

        case .CAST_PTR,.CAST_INT,.CAST_BOOL,.CAST_ADDR:
            _,ok := pop_type(ch, stack, token)
            if !ok {
                return false
            }
            type: Type
            #partial switch intrinsic {
            case .CAST_PTR:  type = PTR_TYPE
            case .CAST_INT:  type = INT_TYPE
            case .CAST_BOOL: type = BOOL_TYPE
            case .CAST_ADDR: type = ADDR_TYPE
            }
            push_type(ch, stack, type, token)

        case .SYSCALL0,.SYSCALL1,.SYSCALL2,.SYSCALL3,
             .SYSCALL4,.SYSCALL5,.SYSCALL6:
            // THIS IS WHY ENUM TOPOLOGY IS IMPORTANT!
            n := (cast(int) intrinsic) - (cast(int) Intrinsic.SYSCALL0)
            if !pop_expected(ch, stack, INT_TYPE, token) {
                return false
            }
            for _ in 0..<n {
                _,ok := pop_type(ch, stack, token)
                if !ok {
                    return false
                }
            }
            push_type(ch, stack, INT_TYPE, token)

        case .ARGC:
            push_type(ch, stack, INT_TYPE, token)

        case .ARGV, .ENVP:
            push_type(ch, stack, PTR_TYPE, token)

        case .DEBUG_STOP:
            bad_token(&ch.compiler, token, "debug stop requested (`???`)")
            return false
        }
    }

    return true
}

check_stack_effect :: proc(
    ch: ^Checker, 
    stack: ^Type_Stack, 
    ins,outs: Type_Stack, 
    token: Token
) -> bool {

    for expected := ins.top; expected != nil; expected = expected.prev {
        if !pop_expected(ch, stack, expected.type, token) {
            return false
        }
    }

    push_outputs :: proc(
        ch: ^Checker, 
        stack: ^Type_Stack, 
        frame: ^Type_Frame, 
        token: Token
    ) {
        if frame == nil {
            return
        }
        push_outputs(ch, stack, frame.prev, token)
        push_type(ch, stack, frame.type, token)
    }

    push_outputs(ch, stack, outs.top, token)
    return true
}
