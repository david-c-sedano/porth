
package porth

import "base:runtime"

import "core:fmt"
import "core:mem"
import vmem "core:mem/virtual"
import "core:log"
import "core:strings"
import "core:os"
import "core:path/filepath"
import "core:time"

import "core:sys/posix"
import "core:sys/windows"

CMD_LINE :: #config(CMD_LINE, false)
HOST_ERROR :: ~u64(0)

when CMD_LINE {
    main :: proc() {
        context.allocator = context.temp_allocator
        context.logger = log.create_console_logger(.Error, {})

        program := os.args[0]
        args := os.args[1:]

        include_paths := make([dynamic]string)
        append(&include_paths, ".", "./std")

        opts: for len(args) > 0 {
            switch args[0] {
            case "-I":
                if len(args) < 2 {
                    fmt.eprintln("ERROR: no path provided for -I")
                    os.exit(1)
                }
                append(&include_paths, args[1])
                args = args[2:]
            case "-h", "-help", "--help":
                usage(program)
                os.exit(0)

            case:
                break opts 
            }
        }
        if len(args) == 0 {
            fmt.eprintln("ERROR: subcommand is not provided")
            os.exit(1)
        }

        subcommand := args[0]
        args = args[1:]
        disasm := false
        silent := false
        stop := false
        switch subcommand {
        case "help":
            usage(program)
            os.exit(0) 

        case "x86_jit":
            jit_opts: for len(args) > 0 {
                switch args[0] {
                case "-disasm":
                    disasm = true
                    args = args[1:]
                case "-silent":
                    silent = true
                    args = args[1:]
                case "-stop":
                    stop = true
                    args = args[1:]

                case:
                    break jit_opts
                }
            }
        case "fmt","lex","summary","checkonly":
            // no additional options
        case:
            fmt.eprintf("ERROR: unknown subcommand `%s`\n", subcommand)
            os.exit(1)
        }

        if len(args) == 0 {
            fmt.eprintf("ERROR: no input file provided for `%s`\n", subcommand)
            os.exit(1)
        }
        input := args[0]
        guest_args := args[1:]
        if len(guest_args) > 0 && (subcommand != "x86_jit") {
            fmt.eprintln("ERROR: unexpected trailing arguments")
            os.exit(1)
        }

        if subcommand == "lex" {
            if !dump_tokens(input) {
                os.exit(1)
            }
            free_all(context.temp_allocator)
            return
        }

        /* the common """pipeline""" */
        ch: Checker
        init_compiler(&ch)
        ch.include_paths = include_paths[:]
        if !compile_file_into_ops(&ch, input) {
            os.exit(1)
        }
        link(&ch)

        // Don't need checking for dumping ir!!!
        if subcommand == "fmt" {
            dump_ir(&ch)
            free_all(context.temp_allocator)
            return
        }

        if !type_check_program(&ch) {
            os.exit(1)
        }

        switch subcommand {
        case "summary":
            print_summary(&ch)
            free_all(context.temp_allocator)
            return

        case "checkonly":
            // done
            free_all(context.temp_allocator)
            return

        case "x86_jit":
            /* Other half of the """pipeline""" */
            gen: x86_Generator
            jit := &gen.jit
            init_x86_generator(&gen)
            if !silent {
                fmt.println("[PORTH x86_jit] Generating Machine Code")
            }
            lower_program_to_x86(&gen, &ch, disasm)
            if !silent {
                fmt.printf("[PORTH x86_jit] Generated %d bytes\n", len(gen.code_buffer))
            }
            if disasm {
                fmt.print(strings.to_string(gen.temp_asm))
                fmt.println()
            }
            if stop {
                free_all(context.temp_allocator)
                os.exit(0)
            }
            make_x86_exe(&gen)
            free_all(context.temp_allocator)
            defer nuke_x86_exe(jit)

            /*  pass args
                NOTE: this does NOT give the program name as the first element of `argv`
                but this is a JIT system so there is no executable name? just pass the source file name maybe?
            */
            argv := make([]cstring, len(guest_args), vmem.arena_allocator(&jit.arena))
            for arg, i in guest_args {
                argv[i] = strings.clone_to_cstring(arg, vmem.arena_allocator(&jit.arena))
            }
            jit.argc = u64(len(guest_args))
            jit.argv = rawptr(raw_data(argv))
            /* setup print */
            jit.print = proc "sysv" (jit: ^x86_Jit, value: u64) {
                context = runtime.default_context()
                fmt.println(transmute(i64) value)
            }
            /* setup syscall handler */
            jit.syscall = syscall_handler

            prepare_terminal()
            defer restore_terminal()

            if !silent {
                fmt.println("[PORTH x86_jit] Entering into the JIT")
            }
            fiat_executio(jit)
            if !silent {
                fmt.println("[PORTH x86_jit] Returned from the JIT")
            }
            
            return
        }

        unreachable()
    } // main

    usage :: proc(name: string, fd := os.stdout) {
        fmt.fprintf(fd, 
    `Usage: %s [OPTIONS] <SUBCOMMAND>
    OPTIONS:
        -I <path>           Add an include path.

    SUBCOMMANDS:
        x86_jit [OPTIONS] <file> [ARGS...] 
            compile to x86 machine code and run the program
            
            OPTIONS:
                -disasm     Dissasemble generated machine code
                -silent     Silent mode (no summary)
                -stop       Do not run the program
            
        lex <file>          Produce lexical analysis of the file
        fmt <file>          Format intermediate representation
        summary <file>      Print summary of the program
        checkonly <file>    Stop after type checking
        help                Print this help and exit.
    `, 
            name
        )
    } // usage

    dump_tokens :: proc(path: string, allocator := context.allocator) -> bool {
        contents, err := os.read_entire_file(path, allocator) 
        if err != nil {
            fmt.eprintf("ERROR: couldn't open `%s`\n", path)
            return false
        }

        source := cast(string) contents
        lexer: Lexer
        init_lexer(&lexer, path, source, allocator)
        lex(source, &lexer)
        ok := true

        for token in lexer.tokens {
            fmt.printf("%4d:%-4d %-16v %q\n",
                token.start.line, token.start.column, token.kind, token.text
            )
            if token.kind == .INVALID {
                ok = false
            }
        }
        return ok
    } // dump_tokens

    dump_ir :: proc(c: ^Compiler) {
        for op, ip in c.ops {
            fmt.printf("%04d %-18v ", ip, op.kind)
            switch op.kind {
            case .INTRINSIC:
                fmt.printf("%v\n", INTRINSICS[cast(Intrinsic) op.operand])

            case .CALL,
                 .CALL_LIKE,
                 .INLINED,
                 .PUSH_ADDR_OF:
                procc := c.procs[int(op.operand)]
                fmt.printf("%s (#%d)\n", procc.name, op.operand)

            case .IF, 
                 .IFSTAR,
                 .ELSE,
                 .DO,
                 .WHILE:
                fmt.printf("-> %04d\n", ip + int(op.operand))
            case .END_WHILE:
                fmt.printf("-> %04d\n", ip - int(op.operand))

            case .PUSH_STR, .PUSH_CSTR:
                fmt.printf("%q\n", c.strlits[int(op.operand)])

            case .PUSH_INT:
                fmt.printf("%d\n", cast(i64) op.operand)

            case .CAST:
                print_type(decode_type(op.operand))
                fmt.printf("\n")

            case .PUSH_LOCAL_VAR:
                offset := op.operand >> 32
                type := decode_type(op.operand & 0xffffffff)
                fmt.printf("offset=%d type=", offset)
                print_type(type)
                fmt.printf("\n")

            case .PUSH_BOOL,.PUSH_PTR,.PUSH_LOCAL_MEM,.PUSH_GLOBAL_MEM,
                 .PUSH_GLOBAL_VAR,.BIND_LET,.BIND_PEEK,.UNBIND,.PUSH_BIND,
                 .PREP_PROC,.RET:
                fmt.printf("%d\n", op.operand)

            case .END_IF:
                fmt.printf("\n")
            }
        }
    } // dump_ir

    print_summary :: proc(ch: ^Checker) {
        reachable, unreachable: int

        for procc in ch.procs {
            begin := int(procc.addr) + 1
            end := begin + procc.size + 1
            
            for ip in begin..<end {
                if ch.snapshots[ip].visited {
                    reachable += 1
                } else {
                    unreachable += 1
                }
            }
        }

        fmt.println("=== PORTH PROGRAM SUMMARY ===")
        fmt.printf("Procedures:         %d\n",       len(ch.procs))
        fmt.printf("Constants:          %d\n",       len(ch.consts))
        fmt.printf("Global Vars:        %d\n",       len(ch.global_vars))
        fmt.printf("Global Mems:        %d\n",       len(ch.global_mems))
        fmt.printf("Global Storage:     %d bytes\n", ch.global_mem_size)
        fmt.printf("String Literals:    %d\n",       len(ch.strlits))
        fmt.printf("Source Files:       %d\n",       len(ch.includes))
        fmt.printf("IR Instructions:    %d\n",       len(ch.ops))
        fmt.printf("Reachable Body ops: %d\n",       reachable)
        fmt.printf("Dead body ops:      %d\n",       unreachable)
        fmt.printf("Relocations:        %d\n",       len(ch.relocs))

        fmt.printf("\nshow procedures? [y/N]: ")
        buf: [128]u8
        n, err := os.read(os.stdin, buf[:])
        if err != nil || n == 0 {
            return
        }
        answer := strings.trim_space(cast(string) buf[:n])
        if !(answer == "y" || answer == "Y") {
            return
        }

        fmt.println("\n=== PROCEDURES ===")
        for procc, id in ch.procs {
            fmt.printf("#%d ", id)
            if procc.inlineable {
                fmt.print("inline ")
            }

            fmt.printf("proc %s (", procc.name)
            print_type_stack(procc.ins.top)
            fmt.print("-- ") // BIKESHEDDER
            print_type_stack(procc.outs.top)
            fmt.println(")")

            fmt.printf("    Address:      %d\n",       procc.addr)
            fmt.printf("    Instructions: %d\n",       procc.size+1)
            fmt.printf("    Local Memory: %d bytes\n", ch.ops[int(procc.addr)].operand)
        }
    } // print_summary

    print_type :: proc(t: Type) {
        switch t.kind {
        case .INT:  fmt.print("int")
        case .BOOL: fmt.print("bool")
        case .PTR:  fmt.print("ptr")
        case .ADDR: fmt.print("addr")
        }
        for _ in 0..<t.indirection {
            fmt.print(" ptr-to")
        }
    } // print_type

    print_type_stack :: proc(frame: ^Type_Frame) {
        if frame == nil {
            return
        }
        print_type_stack(frame.prev)
        print_type(frame.type)
        fmt.print(" ")
    } // print_type_stack

    syscall_handler :: proc "sysv" (jit: ^x86_Jit, number: u64, args: [^]u64, count: u64) -> u64 {

        Host_Call :: enum u64 {
            EXIT        = 0,
            WRITE       = 1,
            SLEEP       = 2,
            IS_TERMINAL = 3,
            RAW_MODE    = 4,
            POLL_CHAR   = 5,
        }

        context = runtime.default_context()
        switch Host_Call(number) {
        case .EXIT:
            if count != 1 {
                return HOST_ERROR
            }
            restore_terminal()
            os.exit(int(transmute(i64) args[0]))

        case .WRITE:
            if count != 3 {
                return HOST_ERROR
            }
            fd := args[0]
            ptr := cast([^]u8) uintptr(args[1])
            size := args[2]
            if size > u64(max(int)) {
                return HOST_ERROR
            }
            if ptr == nil && size != 0 { 
                return HOST_ERROR
            }

            file: ^os.File
            switch fd {
            case 1: file = os.stdout
            case 2: file = os.stderr
            // no writing to file system for now!
            case: return HOST_ERROR
            }

            if size == 0 { 
                return 0
            }
            n, err := os.write(file, ptr[:int(size)])
            if err != nil { 
                return HOST_ERROR
            }
            return u64(n)

        case .SLEEP:
            if count != 1 {
                return HOST_ERROR
            }
            ms := args[0]
            if ms > u64(max(i64)) / u64(time.Millisecond) {
                return HOST_ERROR
            }
            time.sleep(time.Duration(ms) * time.Millisecond)
            return 0

        case .IS_TERMINAL:
            if count != 0 {
                return HOST_ERROR
            }
            return u64(is_terminal())

        case .RAW_MODE:
            if count != 1 {
                return HOST_ERROR
            }
            if !terminal_raw(args[0] != 0) {
                return HOST_ERROR
            }
            return 0

        case .POLL_CHAR:
            if count != 0 {
                return HOST_ERROR
            }
            return poll_char()

        case: return HOST_ERROR
        }
    } // syscall_handler

    /* PLATFORM SPECIFIC GARBAGE */
    when ODIN_OS == .Linux {
        original_mode: posix.termios
        raw_enabled: bool

        is_terminal :: proc() -> bool {
            mode: posix.termios
            return posix.tcgetattr(posix.STDIN_FILENO, &mode) == .OK
        }

        terminal_raw :: proc(enabled: bool) -> bool {
            if enabled == raw_enabled {
                return true
            }
            if enabled {
                if posix.tcgetattr(posix.STDIN_FILENO, &original_mode) != .OK {
                    return false
                }
                mode := original_mode
                mode.c_lflag -= { .ECHO, .ICANON }
                mode.c_cc[.VMIN] = 0
                mode.c_cc[.VTIME] = 0
                if posix.tcsetattr(posix.STDIN_FILENO, .TCSANOW, &mode) != .OK {
                    return false
                }
            } else {
                if posix.tcsetattr(posix.STDIN_FILENO, .TCSANOW, &original_mode) != .OK {
                    return false
                }
            }
            
            raw_enabled = enabled
            return true
        }

        poll_char :: proc() -> u64 {
            if !raw_enabled {
                return HOST_ERROR
            }
            buf: [1]u8
            n := posix.read(posix.STDIN_FILENO, raw_data(buf[:]), 1)
            if n != 1 {
                return HOST_ERROR
            }
            if buf[0] > 127 {
                return HOST_ERROR
            }
            return u64(buf[0])
        }

        prepare_terminal :: proc() {
            // easy
        }
        restore_terminal :: proc() {
            terminal_raw(false)
        }
    } // ODIN_OS == .Linux

    when ODIN_OS == .Windows {
        original_input_mode: windows.DWORD
        original_output_mode: windows.DWORD
        raw_enabled: bool
        output_mode_saved: bool 

        is_terminal :: proc() -> bool {
            stdin := windows.GetStdHandle(windows.STD_INPUT_HANDLE)
            mode: windows.DWORD
            return bool(windows.GetConsoleMode(stdin, &mode))
        }

        terminal_raw :: proc(enabled: bool) -> bool {
            if enabled == raw_enabled {
                return true
            }
            stdin := windows.GetStdHandle(windows.STD_INPUT_HANDLE)
            if enabled {
                if !windows.GetConsoleMode(stdin, &original_input_mode) {
                    return false
                }
                mode := original_input_mode
                mode &= ~windows.ENABLE_ECHO_INPUT
                mode &= ~windows.ENABLE_LINE_INPUT
                if !windows.SetConsoleMode(stdin, mode) {
                    return false
                }
            } else {
                if !windows.SetConsoleMode(stdin, original_input_mode) {
                    return false
                }
            }
            raw_enabled = enabled
            return true
        }

        poll_char :: proc() -> u64 {
            if !raw_enabled {
                return HOST_ERROR
            }
            stdin := windows.GetStdHandle(windows.STD_INPUT_HANDLE)

            for {
                event: windows.INPUT_RECORD
                count: u32
                if !windows.PeekConsoleInputW(stdin, &event, 1, &count) {
                    return HOST_ERROR
                }
                if count == 0 {
                    return HOST_ERROR
                }
                if !windows.ReadConsoleInputW(stdin, &event, 1, &count) {
                    return HOST_ERROR
                }

                if event.EventType != .KEY_EVENT {
                    continue
                }
                key := event.Event.KeyEvent
                if !key.bKeyDown {
                    continue
                }
                ch := key.uChar.UnicodeChar
                if ch == 0 || ch > 127 {
                    continue
                }
                return u64(ch)
            }

            unreachable()
        }

        prepare_terminal :: proc() {
            stdout := windows.GetStdHandle(windows.STD_OUTPUT_HANDLE)
            if !windows.GetConsoleMode(stdout, &original_output_mode) {
                return
            }
            mode := original_output_mode
            mode |= windows.ENABLE_PROCESSED_OUTPUT
            mode |= windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING
            output_mode_saved = bool(windows.SetConsoleMode(stdout, mode))
        }

        restore_terminal :: proc() {
            terminal_raw(false)
            if output_mode_saved {
                stdout := windows.GetStdHandle(windows.STD_OUTPUT_HANDLE)
                if windows.SetConsoleMode(stdout, original_output_mode) {
                    output_mode_saved = false
                }
            }
        }
    } // ODIN_OS == .Windows

} // CMD_LINE
