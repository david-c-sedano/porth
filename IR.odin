
package porth

Op :: struct {
    kind: Op_Kind,
    operand: u64,
    token: Token,
}

Const :: struct {
    name: string,
    token: Token,
    value: u64,
    type: Type,
}

Proc :: struct {
    name: string,
    addr: u64,
    token: Token,
    ins,outs: Type_Stack,
    inlineable: bool,
    size: int,
}

Var :: struct {
    name: string,
    offset: u64,
    token: Token,
    type: Type,
    global_id: int,
}

Memory :: struct {
    name: string,
    offset: u64,
    token: Token,
}

Type_Frame :: struct {
    type: Type,
    token: Token,
    prev: ^Type_Frame,
}

Type_Stack :: struct {
    top: ^Type_Frame,
    count: int,
}

Type :: struct {
    kind: Type_Kind,
    indirection: int,
}

INT_TYPE  :: Type{ kind = .INT  }
BOOL_TYPE :: Type{ kind = .BOOL }
PTR_TYPE  :: Type{ kind = .PTR  }
ADDR_TYPE :: Type{ kind = .ADDR }

Type_Kind :: enum {
    INT,
    PTR,
    BOOL,
    ADDR,
}

Op_Kind :: enum {
    PUSH_INT,
    PUSH_BOOL,
    PUSH_PTR,
    PUSH_ADDR_OF,
    PUSH_LOCAL_MEM,
    PUSH_GLOBAL_MEM,
    PUSH_LOCAL_VAR,
    PUSH_GLOBAL_VAR,
    PUSH_STR,
    PUSH_CSTR,
    IF,
    IFSTAR,
    ELSE,
    END_IF,
    END_WHILE,
    PREP_PROC,
    RET,
    CALL,
    INLINED,
    WHILE,
    DO,
    CALL_LIKE,
    BIND_LET,
    BIND_PEEK,
    UNBIND,
    PUSH_BIND,
    CAST,
    INTRINSIC,
}

Intrinsic :: enum {
    PLUS,
    MINUS,
    MUL,
    DIVMOD,
    IDIVMOD,
    MAX,
    EQ,
    GT,
    LT,
    GE,
    LE,
    NE,
    SHR,
    SHL,
    OR,
    AND,
    NOT,
    PRINT,
    DUP,
    SWAP,
    DROP,
    OVER,
    ROT,
    LOAD8,
    STORE8,
    LOAD16,
    STORE16,
    LOAD32,
    STORE32,
    LOAD64,
    STORE64,
    LOAD_PTR_TO,
    STORE_PTR_TO,
    CAST_PTR,
    CAST_INT,
    CAST_BOOL,
    CAST_ADDR,
    ARGC,
    ARGV,

    SYSCALL0,
    SYSCALL1,
    SYSCALL2,
    SYSCALL3,
    SYSCALL4,
    SYSCALL5,
    SYSCALL6,

    ENVP,
    DEBUG_STOP,
}

INTRINSICS := [Intrinsic]string {
    .PLUS         = "+",
    .MINUS        = "-",
    .MUL          = "*",
    .DIVMOD       = "divmod",
    .IDIVMOD      = "idivmod",
    .MAX          = "max",
    .EQ           = "=",
    .GT           = ">",
    .LT           = "<",
    .GE           = ">=",
    .LE           = "<=",
    .NE           = "!=",
    .SHR          = "shr",
    .SHL          = "shl",
    .OR           = "or",
    .AND          = "and",
    .NOT          = "not",
    .PRINT        = "print",
    .DUP          = "dup",
    .SWAP         = "swap",
    .DROP         = "drop",
    .OVER         = "over",
    .ROT          = "rot",
    .LOAD8        = "@8",
    .STORE8       = "!8",
    .LOAD16       = "@16",
    .STORE16      = "!16",
    .LOAD32       = "@32",
    .STORE32      = "!32",
    .LOAD64       = "@64",
    .STORE64      = "!64",
    .LOAD_PTR_TO  = "@",
    .STORE_PTR_TO = "!",
    .CAST_PTR     = "cast(ptr)",
    .CAST_INT     = "cast(int)",
    .CAST_BOOL    = "cast(bool)",
    .CAST_ADDR    = "cast(addr)",
    .ARGC         = "argc",
    .ARGV         = "argv",
    .SYSCALL0     = "syscall0",
    .SYSCALL1     = "syscall1",
    .SYSCALL2     = "syscall2",
    .SYSCALL3     = "syscall3",
    .SYSCALL4     = "syscall4",
    .SYSCALL5     = "syscall5",
    .SYSCALL6     = "syscall6",

    .ENVP       = "envp",
    .DEBUG_STOP = "???",
}
