
package porth

import "base:runtime"
import "core:strings"
import vmem "core:mem/virtual"

Token_Kind :: enum {
    INVALID,
    EOF,
    INT,
    WORD,
    STR,
    CSTR,
    CHAR,

    // is_keyword token = .KEYWORD_BEGIN < token.kind < .KEYWORD_END
    KEYWORD_BEGIN,
        IF,
        IFSTAR,
        ELSE,
        END,
        WHILE,
        DO,
        INCLUDE,
        MEMORY,
        PROC,
        CONST,
        OFFSET,
        RESET,
        ASSERT,
        IN,
        BIKESHEDDER, // Tsoding answer me.... WTF IS A BIKESHEDDER
        INLINE,
        HERE,
        ADDR_OF,
        CALL_LIKE,
        LET,
        PEEK,
        RETURN,
        VAR,
        CAST,
    KEYWORD_END,
}

KEYWORDS := #partial [Token_Kind]string {
    .IF          = "if",
    .IFSTAR      = "if*",
    .ELSE        = "else",
    .END         = "end",
    .WHILE       = "while",
    .DO          = "do",
    .INCLUDE     = "include",
    .MEMORY      = "memory",
    .PROC        = "proc",
    .CONST       = "const",
    .OFFSET      = "offset",
    .RESET       = "reset",
    .ASSERT      = "assert",
    .IN          = "in",
    .BIKESHEDDER = "--",
    .INLINE      = "inline",
    .HERE        = "here",
    .ADDR_OF     = "addr-of",
    .CALL_LIKE   = "call-like",
    .LET         = "let",
    .PEEK        = "peek",
    .RETURN      = "return",
    .VAR         = "var",
    .CAST        = "cast",
}

Token :: struct {
    text: string,
    kind: Token_Kind,
    file_path: string,
    source: string,
    start,end: Source_Pos,
    using value: struct #raw_union {
        as_u8: u8,
        as_int: int,
        as_str: string, 
    }
}

Source_Pos :: struct {
    offset,line,column: int,
}

Lexer :: struct {
    ctx: runtime.Context,
    tokens: [dynamic]Token,
    current_file: string,
    entire_source: string,
    using cursor: Source_Pos,
}

init_lexer :: proc(
    lexer: ^Lexer, 
    file_path: string, 
    source: string, 
    allocator := context.allocator
) {
    ctx := runtime.default_context()
    ctx.allocator = allocator 
    lexer.ctx = ctx
    lexer.tokens = make([dynamic]Token, ctx.allocator)
    lexer.column = 1
    lexer.line = 1
    lexer.current_file = file_path
    lexer.entire_source = source
}

// And they told me you needed Haskell to do functional programming........
lex :: proc "contextless" (source: string, lexer: ^Lexer) {
    if len(source) == 0 { 
        context = lexer.ctx
        append(&lexer.tokens, Token{
            kind      = .EOF,
            file_path = lexer.current_file,
            source    = lexer.entire_source,
            start     = lexer.cursor,
            end       = lexer.cursor,
        })
        return
    }
    start := lexer.cursor
    x,xs := source[0],source[1:]

    switch x {
    case ' ','\t','\r':
        lexer.offset += 1
        lexer.column += 1
        #must_tail lex(xs,lexer)
        return

    case '\n':
        lexer.offset += 1
        lexer.line += 1
        lexer.column = 1
        #must_tail lex(xs,lexer)
        return

    case '/':
        if len(xs) > 0 && xs[0] == '/' {
            n := 0
            for n < len(source) && source[n] != '\n' {
                n += 1
            }
            lexer.offset += n
            lexer.column += n
            #must_tail lex(source[n:], lexer)
            return
        }

    case '"','\'','`':
        
        unescape :: proc "contextless" (
            source: string, lexer: ^Lexer
        ) -> (kind: Token_Kind, value: string, width: int) {
            context = lexer.ctx
            quote := source[0]
            b := strings.builder_make(lexer.ctx.allocator)
            i := 1
            for i < len(source) {
                c := source[i]
                if c == '\n' && quote != '`' {
                    return .INVALID, "", i
                }
                if c == quote {
                    i+=1
                    if quote == '\'' {
                        if strings.builder_len(b) != 1 {
                            return .INVALID, "", i
                        }
                        return .CHAR, strings.to_string(b), i
                    }
                    if i < len(source) && source[i] == 'c' {
                        strings.write_byte(&b, 0)
                        return .CSTR, strings.to_string(b), i+1
                    }
                    return .STR, strings.to_string(b), i
                }

                // NOTE: probably don't have to call `unescape` in raw strings but w/e
                if c == '\\' && quote != '`' {
                    if i+1 >= len(source) {
                        return .INVALID, "", len(source)
                    }
                    switch source[i+1] {
                    case 'n': c = '\n'
                    case 'r': c = '\r'
                    case '\\': c = '\\'
                    case '"': c = '"'
                    case '\'': c = '\''
                    case:
                        return .INVALID, "", i+2
                    }
                    i+=2
                } else {
                    i += 1
                }
                strings.write_byte(&b, c)
            }
            return .INVALID, "", len(source)
        }

        kind, value, n := #force_inline unescape(source, lexer)
        token: Token
        token.text = source[:n]
        token.kind = kind
        token.file_path = lexer.current_file
        token.source = lexer.entire_source
        token.start = start
        lexer.offset += n
        for i in 0..<n {
            if source[i] == '\n' {
                lexer.line += 1
                lexer.column = 1
            } else {
                lexer.column += 1
            }
        }
        token.end = lexer.cursor

        #partial switch kind {
        case .CHAR:
            token.as_u8 = value[0]
        case .STR, .CSTR:
            token.as_str = value
        }
        context = lexer.ctx
        append(&lexer.tokens, token)
        #must_tail lex(source[n:], lexer)
        return 
    }

    n := 0
    for n < len(source) {
        c := source[n]
        if c == ' ' || c == '\t' || c == '\r' || c == '\n' {
            break
        }
        n += 1
    }

    try_int :: proc "contextless" (word: string) -> (value: int, ok: bool) {
        s := word
        negative := false
        if len(s) > 0 && s[0] == '-' {
            negative = true
            s = s[1:]
        }

        base := 10
        if len(s) >= 2 && s[0] == '0' {
            switch s[1] {
            case 'x':
                base = 16
                s = s[2:]
            case 'o':
                base = 8
                s = s[2:]
            case 'b': 
                base = 2
                s = s[2:]
            }
        }

        found_digit := false
        for i in 0..<len(s) {
            c := s[i]
            if c == '_' {
                continue
            }
            digit := -1
            switch {
            case '0' <= c && c <= '9':
                digit = int(c - '0')
            case 'a' <= c && c <= 'f':
                digit = int(c - 'a') + 10
            case 'A' <= c && c <= 'F':
                digit = int(c - 'A') + 10
            }
            if digit < 0 || digit >= base {
                return 0, false
            }
            found_digit = true
            value = value * base + digit
        }

        if !found_digit {
            return 0, false
        }
        if negative {
            value = -value
        }
        return value, true
    }

    word := source[:n]
    kind := Token_Kind.WORD
    integer, is_int := #force_inline try_int(word)
    if is_int {
        kind = .INT
    } else {
        for keyword,keyword_kind in KEYWORDS {
            if !(.KEYWORD_BEGIN < keyword_kind && keyword_kind < .KEYWORD_END) {
                continue
            }
            if keyword == word {
                kind = keyword_kind
                break
            }
        }
    }

    lexer.offset += n
    lexer.column += n

    token: Token
    token.text = word
    token.kind = kind
    token.file_path = lexer.current_file
    token.source = lexer.entire_source
    token.start = start
    token.end = lexer.cursor
    if is_int do token.as_int = integer
    context = lexer.ctx
    append(&lexer.tokens, token)
    #must_tail lex(source[n:],lexer)
}
