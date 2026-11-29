
package porth

import "core:fmt"
import "core:log"
import "core:strings"
import "core:path/filepath"

bad_token :: proc(c: ^Compiler, token: Token, msg: string, args: ..any) {

    source_line :: proc(source: string, offset: int) -> (line: string, column: int) {
        offset := clamp(offset, 0, len(source))
        start := offset
        for start > 0 && source[start-1] != '\n' {
            start -= 1
        }
        end := offset
        for end < len(source) && source[end] != '\n' {
            end += 1
        }
        if end > start && source[end-1] == '\r' {
            end -= 1
        }
        return source[start:end], offset - start
    }

    line, column := source_line(token.source, token.start.offset)
    message := fmt.aprintf(msg, ..args, allocator = c.allocator)
    span := max(1, token.end.offset - token.start.offset)
    span = min(span, max(1, len(line) - column))
    padding := strings.repeat(" ", column,  allocator = c.allocator)
    underline := strings.repeat("^", span, allocator = c.allocator)

    if token.kind != .EOF {
        log.errorf("%s:%d:%d: %s\n %s\n %s\x1b[31m%s\x1b[0m",
            relative_path(token.file_path),
            token.start.line,
            token.start.column,
            message,
            line,
            padding,
            underline
        )
    } else {
        log.errorf("%s:%d:%d: %s\n",
            relative_path(token.file_path),
            token.start.line,
            token.start.column,
            message
        )
    }
}

relative_path :: proc(path: string) -> string {
    cwd, err := filepath.abs(".", context.temp_allocator)
    if err != nil do return path
    relative, rel_err := filepath.rel(cwd, path, context.temp_allocator)
    if rel_err != .None do return path
    normalized, err2 := filepath.replace_separators(
        relative, '/', context.temp_allocator,
    )
    if err2 != nil do return relative

    return normalized
}
