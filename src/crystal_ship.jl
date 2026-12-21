# module Doors

using Sockets: Sockets, TCPSocket

mutable struct App
    into::Module
    started_notify::Base.Event
    closed_notify::Condition
    runloop_cancellable::Union{Nothing,Cancellable}
    is_running::Bool
    server_port::Union{Nothing,Integer}
    function App(; into::Module,
                   started_notify::Base.Event = Base.Event(),
                   closed_notify::Condition = Condition(),
                   runloop_cancellable::Union{Nothing,Cancellable} = nothing,
                   is_running::Bool = false,
                   server_port::Union{Nothing,Integer} = nothing)
        new(into, started_notify, closed_notify, runloop_cancellable, is_running, server_port)
    end
end

struct ShutdownException <: Exception
    msg::AbstractString
end

const token_runexpr      = "<Doors::token_runexpr>"
const token_runfile      = "<Doors::token_runfile>"
const token_return_value = "<Doors::token_return_value>"
const token_end          = "<Doors::token_end>"
const PORT::UInt16  = 3001

if VERSION < v"1.12"
const isdefinedglobal = isdefined
end
function check_revise(into::Module)
    if @invokelatest isdefinedglobal(into, :Revise)
        Revise = @invokelatest getglobal(into, :Revise)
        if isa(Revise, Module) && isdefinedglobal(Revise, :revise)
            revise = getglobal(Revise, :revise)
            if revise isa Function
                @invokelatest revise()
                # @info revise
            end
        end
    end
end

function serverRun(::typeof(Base.eval), into::Module, expr_str::String, cancel_src::CancellationTokenSource, sock::TCPSocket, args::Vector{String})
    expr = Meta.parse(expr_str)
    @noinline f() = Base.eval(into, expr)
    serverRun(f, cancel_src, sock, args)
end

function serverRun(::typeof(Base.include), into::Module, filepath::String, cancel_src::CancellationTokenSource, sock::TCPSocket, args::Vector{String})
    check_revise(into)

    @noinline f() = Base.include(into, filepath)
    serverRun(f, cancel_src, sock, args)
end

const have_color = get(Base.stdout, :color, false)::Bool

function serverRun(f::Function, cancel_src::CancellationTokenSource, sock::TCPSocket, args::Vector{String})
    empty!(ARGS)
    push!(ARGS, args...)

    # from IOCapture.jl/src/IOCapture.jl  function capture
    # Redirect both the `stdout` and `stderr` streams to a single `Pipe` object.
    pipe = Pipe()
    Base.link_pipe!(pipe; reader_supports_async = true, writer_supports_async = true)
    pipe_ioc = IOContext(pipe.in, :color => have_color)

    buffer_redirect_task = @async begin
        write(sock, pipe)
    end

    return_value = nothing
    cancellable_t = cancellable_spawn(cancel_src) do
        redirect_stdio(; stdout=pipe_ioc, stderr=pipe_ioc, stdin=devnull) do
            return_value = try
                f()
            catch err
                repr(string(err))
            end
        end
    end
    if VERSION >= v"1.12"
        wait(cancellable_t.task; throw=false)
    else
        wait(cancellable_t.task)
    end

    close(pipe_ioc)
    wait(buffer_redirect_task)
    close(pipe)

    print(sock, token_return_value)
    print(sock, return_value)
    println(sock, token_end)
end

function serverReplyError(sock::TCPSocket, ex)
    @debug :serverReplyError sock ex

    bt = backtrace()
    write_error(sock, ex, bt)
    println(sock, token_end)
end

function write_error(io::IO, ex, bt::Vector{Union{Ptr{Nothing}, Base.InterpreterIP}})
    io_context = IOContext(io, :color => have_color)
    printstyled(io_context, "ERROR: ", color = :red)
    showerror(io_context, ex, bt; backtrace=true)
    println(io)
end

function async_process(sock::TCPSocket, into::Module)
    cancel_src = CancellationTokenSource()
    try
        mode::String = readline(sock)
        if mode == token_runexpr
            expr_str::String = readuntil(sock, token_end)
            serverRun(Base.eval, into, expr_str, cancel_src, sock, String[])
        elseif mode == token_runfile
            dir = readline(sock)
            filepath = readline(sock)
            args = Base.eval(Meta.parse(readline(sock)))
            rest::String = readuntil(sock, token_end)
            Base.PROGRAM_FILE = basename(filepath)
            @noinline do_serverRun() = serverRun(Base.include, into, filepath, cancel_src, sock, args)
            cd(do_serverRun, dir)
        else
            ex = ArgumentError(mode)
            serverReplyError(sock, ex)
        end
    catch ex
        cancel!(cancel_src)
        if ex isa ShutdownException
        else
            if ex isa TaskFailedException ||
               ex isa IOError # IOError: write: broken pipe (EPIPE)
            else
                # SystemError: dup: Bad file descriptor
                @info :async_process
                bt = backtrace()
                showerror(Base.stdout, ex, bt; backtrace=true)
            end
            serverReplyError(sock, ex)
        end
    end
end

function showerror_with_backtrace(io::IO, ex)
    bt = backtrace()[1:min(end, 10)]
    showerror(io, ex, bt; backtrace=true)
    println(io)
end


### App
function create_app(; port::Union{typeof(any), Integer} = PORT, into::Module)::App
    app = App(; into)
    cancel_src = CancellationTokenSource()
    cancellable_t = cancellable_async(cancel_src) do
        runloop(app, port)
    end
    app.runloop_cancellable = cancellable_t
    app
end

function runloop(app::App, port::Union{typeof(any), Integer})
    host = Sockets.localhost
    if port === any
        (server_port, tcp_server) = Sockets.listenany(host, PORT)
    else
        server_port = port
        tcp_server = Sockets.listen(host, port)
    end
    app.is_running = true
    app.server_port = server_port
    notify(app.started_notify)
    @debug :runloop tcp_server Int(server_port)
    while isopen(tcp_server) && app.is_running
        src = CancellationTokenSource()
        sock::TCPSocket = accept(tcp_server; cancel=CancellationToken(src))
        f = Base.Fix2(async_process, app.into)
        g() = f(sock)
        task = Task(g)
        schedule(task)
        yield()
    end
    close(tcp_server)
    notify(app.closed_notify)
end

function shutdown(app::App)
    app.is_running = false
    if support_cancellation
        cancel!(app.runloop_cancellable.src)
        spin()
    else
        @async Base.throwto(app.runloop_cancellable.task, ShutdownException("shutdown"))
    end
end

### client
function request_runfile(sock::TCPSocket, tup::Tuple{String, String, Vector{String}})
    (dir::String, filepath::String, args::Vector{String}) = tup
    println(sock, token_runfile)
    println(sock, dir)
    println(sock, filepath)
    println(sock, repr(args))
    println(sock, token_end)
end

# using JuliaSyntaxHighlighting: highlight
highlight(expr_str::String) = expr_str

function request_runexpr(sock::TCPSocket, expr_str::String)
    printstyled(Base.stdout, "julia> ", color = :light_green)
    println(Base.stdout, highlight(expr_str))

    println(sock, token_runexpr)
    print(sock, expr_str)
    println(sock, token_end)
end

function conn_and_req(
    f::Union{
        Base.Fix2{typeof(request_runfile), Tuple{String, String, Vector{String}}},
        Base.Fix2{typeof(request_runexpr), String}},
    port::Integer)::Returns{String}
    sock = Sockets.connect(port)
    f(sock)

    pre_buf = ""
    while !eof(sock)
        bytes = readavailable(sock)
        str = String(bytes)
        if occursin(token_return_value, str)
            (out, rest) = split(str, token_return_value)
            print(Base.stdout, out)
            pre_buf = rest
            break
        elseif occursin(token_end, str)
            pre_buf = str
            break
        else
            print(Base.stdout, str)
        end
    end
    if occursin(token_end, pre_buf)
        (out, _) = split(pre_buf, token_end)
        return_value_str = String(out)
        Returns(return_value_str)
    else
        return_value_str = string(pre_buf, readuntil(sock, token_end))
        Returns(return_value_str)
    end
end

# module Doors
