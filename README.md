
This is an implementation of Tsoding's [Porth Programming Language](https://www.youtube.com/watch?v=8QP2fDBIxjM&list=PLpM-Dvs8t0VbMZA7wW9aR3EtBqe2kinu4)

It's different though, because it uses Odin's `rexcode` package to do JIT compilation.

I wrote this with the intention of using it as some kind of embeddable library, but you can compile a "command line interface" with
```
odin build . -define:CMD_LINE=true -out:porth
```
though make sure to set `out` to `porth.exe` on windows....

the CLI is also used for testing, so if you want to run tests just do
```
python test.py run tests
```

# TODO:
Add `tmp_buffer.porth` and `string.porth` tests 
