-module(dream_postgres_driver_errors_SUITE).

%% The tagged errors of the driver, each made by a real failure: the
%% errors of a connect that the pool gives to a checkout, a pool that is
%% busy, a server that drops the connection during a query, a parameter
%% that a type module cannot encode, and a reply that is not PostgreSQL
%% protocol. The tests that need a server run on each server of
%% DREAM_POSTGRES_DRIVER_PORTS (see
%% dream_postgres_driver_test_utils:version_pools/1), or on the default
%% test server.

-compile(export_all).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

all() ->
    [wrong_password, missing_database, server_down, unknown_host, tls_refused,
     pool_busy, connection_lost_during_query, idle_connection_ended_by_server,
     server_ends_session, connection_reset_during_query,
     parameter_encode_failed, protocol_error_reply, socket_closed_during_query].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(dream_postgres_driver),
    {ok, _} = dream_postgres_driver_sup:start_child(dream_postgres_driver_default,
                                                    #{pool_size => 1,
                                                      database => "test",
                                                      user => "test",
                                                      password => "password"}),
    Ports = case os:getenv("DREAM_POSTGRES_DRIVER_PORTS") of
                false -> [5432];
                Text -> [list_to_integer(P) || P <- string:lexemes(Text, ",")]
            end,
    [{ports, Ports} | Config].

end_per_suite(_Config) ->
    application:stop(dream_postgres_driver),
    dream_postgres_driver_test_utils:clear_types(dream_postgres_driver_default),
    ok.

%% connect errors

wrong_password(Config) ->
    [?assertMatch({error, {connect_failed, {dream_postgres_driver_error,
                                            #{code := <<"28P01">>, severity := <<"FATAL">>}}}},
                  query_on_new_pool(#{port => Port, password => "wrong"}))
     || Port <- ?config(ports, Config)].

missing_database(Config) ->
    [?assertMatch({error, {connect_failed, {dream_postgres_driver_error,
                                            #{code := <<"3D000">>,
                                              message := <<"database \"no_such_database\" does not exist">>}}}},
                  query_on_new_pool(#{port => Port, database => "no_such_database"}))
     || Port <- ?config(ports, Config)].

%% nothing listens on the port
server_down(_Config) ->
    ?assertEqual({error, {connect_failed, {socket_error, econnrefused}}},
                 query_on_new_pool(#{port => free_port()})).

%% .invalid is a name that never resolves (RFC 6761)
unknown_host(_Config) ->
    ?assertEqual({error, {connect_failed, {dns_failed, <<"no-such-host.invalid">>}}},
                 query_on_new_pool(#{host => "no-such-host.invalid"})).

%% the test servers have no SSL
tls_refused(Config) ->
    [?assertEqual({error, {connect_failed, {tls_error, ssl_refused}}},
                  query_on_new_pool(#{port => Port, ssl => true,
                                      ssl_options => [{verify, verify_none}]}))
     || Port <- ?config(ports, Config)].

%% a pool that is connected but busy is still none_available
pool_busy(_Config) ->
    {ok, Ref, Conn} = dream_postgres_driver:checkout(dream_postgres_driver_default),
    try
        ?assertEqual({error, none_available_no_queuing},
                     dream_postgres_driver:query("select 1", [], #{pool_options => [{queue, false}]}))
    after
        dream_postgres_driver:checkin(Ref, Conn)
    end.

%% errors during a query

%% the server ends the session of a connection that a caller has checked
%% out: the next query on that connection gets {socket_error, closed}, and
%% after the checkin the pool does not give that connection out again
connection_lost_during_query(Config) ->
    [begin
         Pool = start_pool(#{port => Port}),
         Other = start_pool(#{port => Port}),
         try
             {ok, Ref, Conn} = dream_postgres_driver:checkout(Pool),
             #{rows := [{Pid}]} = dream_postgres_driver:query("select pg_backend_pid()", [], #{}, Conn),
             [{true}] = rows(Other, ["select pg_terminate_backend(", integer_to_list(Pid), ")"]),
             ?assertEqual({error, {socket_error, closed}},
                          dream_postgres_driver:query("select 1", [], #{}, Conn)),
             dream_postgres_driver:checkin(Ref, Conn),
             [{NewPid}] = rows(Pool, "select pg_backend_pid()"),
             ?assertNotEqual(Pid, NewPid)
         after
             stop_pool(Pool),
             stop_pool(Other)
         end
     end || Port <- ?config(ports, Config)].

%% the server ends the session of a connection that is idle in the pool:
%% the pool removes it, its process connects again, and the next query
%% runs on the new session
idle_connection_ended_by_server(Config) ->
    [begin
         Name = "errors_idle_" ++ integer_to_list(erlang:unique_integer([positive])),
         Pool = start_pool(#{port => Port, application_name => Name}),
         Other = start_pool(#{port => Port}),
         try
             [{Pid}] = rows(Pool, "select pg_backend_pid()"),
             [{true}] = rows(Other, ["select pg_terminate_backend(", integer_to_list(Pid), ")"]),
             %% the new session exists only after the pool removed the old
             %% connection and its process connected again
             wait_for_new_session(Other, Name, Pid),
             [{NewPid}] = rows(Pool, "select pg_backend_pid()"),
             ?assertNotEqual(Pid, NewPid)
         after
             stop_pool(Pool),
             stop_pool(Other)
         end
     end || Port <- ?config(ports, Config)].

%% the session of a pool query ends during the query
server_ends_session(Config) ->
    [begin
         Pool = start_pool(#{port => Port}),
         try
             ?assertEqual({error, {socket_error, closed}},
                          dream_postgres_driver:query("select pg_terminate_backend(pg_backend_pid())", [],
                                                      #{pool => Pool})),
             ?assertEqual([{1}], rows(Pool, "select 1"))
         after
             stop_pool(Pool)
         end
     end || Port <- ?config(ports, Config)].

%% A TCP proxy between the pool and the server resets the connection of the
%% pool (SO_LINGER 0, so the close sends RST) when it sees the query text
%% pg_sleep, before the server gets it. The driver waits for the answer and
%% gets econnreset. The pool then does not give out that connection.
connection_reset_during_query(Config) ->
    [begin
         {ProxyPort, Proxy} = reset_proxy(Port, <<"pg_sleep">>),
         Pool = start_pool(#{port => ProxyPort}),
         try
             ?assertEqual({error, {socket_error, econnreset}},
                          dream_postgres_driver:query("select pg_sleep(1)", [], #{pool => Pool})),
             ?assertEqual([{1}], rows(Pool, "select 1"))
         after
             stop_pool(Pool),
             Proxy ! stop
         end
     end || Port <- ?config(ports, Config)].

%% Relays each connection to the server on Port. A connection whose client
%% sends Trigger is reset instead.
reset_proxy(Port, Trigger) ->
    Self = self(),
    Proxy = spawn(fun() ->
                          {ok, Listen} = gen_tcp:listen(0, [binary, {active, false},
                                                            {ip, {127, 0, 0, 1}}]),
                          {ok, ProxyPort} = inet:port(Listen),
                          Self ! {proxy_port, ProxyPort},
                          Acceptor = spawn_link(fun() -> proxy_accept(Listen, Port, Trigger) end),
                          receive stop -> exit(Acceptor, kill), gen_tcp:close(Listen) end
                  end),
    ProxyPort = receive {proxy_port, P} -> P end,
    {ProxyPort, Proxy}.

proxy_accept(Listen, Port, Trigger) ->
    {ok, Client} = gen_tcp:accept(Listen),
    {ok, Server} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    Pid = spawn(fun() -> proxy_relay(Client, Server, Trigger) end),
    ok = gen_tcp:controlling_process(Client, Pid),
    ok = gen_tcp:controlling_process(Server, Pid),
    Pid ! go,
    proxy_accept(Listen, Port, Trigger).

proxy_relay(Client, Server, Trigger) ->
    receive go -> ok end,
    ok = inet:setopts(Client, [{active, true}]),
    ok = inet:setopts(Server, [{active, true}]),
    proxy_loop(Client, Server, Trigger).

proxy_loop(Client, Server, Trigger) ->
    receive
        {tcp, Client, Data} ->
            case binary:match(Data, Trigger) of
                nomatch ->
                    ok = gen_tcp:send(Server, Data),
                    proxy_loop(Client, Server, Trigger);
                _ ->
                    ok = inet:setopts(Client, [{linger, {true, 0}}]),
                    gen_tcp:close(Client),
                    gen_tcp:close(Server)
            end;
        {tcp, Server, Data} ->
            _ = gen_tcp:send(Client, Data),
            proxy_loop(Client, Server, Trigger);
        {tcp_closed, _} ->
            gen_tcp:close(Client),
            gen_tcp:close(Server)
    end.

wait_for_connect_error(Pool) ->
    case dream_postgres_driver_pool:last_connect_error(Pool) of
        undefined ->
            timer:sleep(10),
            wait_for_connect_error(Pool);
        _ ->
            ok
    end.

wait_for_new_session(Other, Name, OldPid) ->
    Sql = ["select count(*) from pg_stat_activity where application_name = '", Name,
           "' and pid <> ", integer_to_list(OldPid)],
    case rows(Other, Sql) of
        [{0}] ->
            timer:sleep(10),
            wait_for_new_session(Other, Name, OldPid);
        [{1}] ->
            ok
    end.

%% pg_raw cannot take the size of an integer: a raw exception of a type
%% module is encode_failed with the type name
parameter_encode_failed(Config) ->
    [begin
         Pool = start_pool(#{port => Port}),
         try
             ?assertEqual({error, {encode_failed, <<"text">>, {error, badarg}}},
                          dream_postgres_driver:query("select $1::text", [1], #{pool => Pool})),
             ?assertEqual([{1}], rows(Pool, "select 1"))
         after
             stop_pool(Pool)
         end
     end || Port <- ?config(ports, Config)].

%% a fake server that logs in and then answers a query with a message
%% type that PostgreSQL does not have
protocol_error_reply(_Config) ->
    {Port, Server} = fake_server(fun(Socket) -> gen_tcp:send(Socket, <<$!, 4:32>>) end),
    {ok, Conn} = dream_postgres_driver_handler:open(fake, #{host => "127.0.0.1", port => Port,
                                                           user => "test", password => "password",
                                                           database => "test"}),
    try
        ?assertEqual({error, {protocol_error, {unknown_message_type, $!}}},
                     dream_postgres_driver_handler:extended_query(Conn, "select 1", [], #{}))
    after
        dream_postgres_driver_handler:close(Conn),
        Server ! stop
    end.

%% a fake server that logs in and then closes the connection when a query
%% comes
socket_closed_during_query(_Config) ->
    {Port, Server} = fake_server(fun(Socket) -> gen_tcp:close(Socket) end),
    {ok, Conn} = dream_postgres_driver_handler:open(fake, #{host => "127.0.0.1", port => Port,
                                                           user => "test", password => "password",
                                                           database => "test"}),
    try
        ?assertEqual({error, {socket_error, closed}},
                     dream_postgres_driver_handler:extended_query(Conn, "select 1", [], #{}))
    after
        dream_postgres_driver_handler:close(Conn),
        Server ! stop
    end.

%% helpers

%% the first query of a new pool, which cannot connect, after its first
%% connect failed (before that, the pool does not know the error yet). A
%% short queue target and interval make the pool give up on the checkout
%% sooner.
query_on_new_pool(Settings) ->
    Pool = start_pool(maps:merge(#{queue_target => 10, queue_interval => 50}, Settings)),
    try
        wait_for_connect_error(Pool),
        dream_postgres_driver:query("select 1", [], #{pool => Pool})
    after
        stop_pool(Pool)
    end.

start_pool(Settings) ->
    Pool = list_to_atom("errors_" ++ integer_to_list(erlang:unique_integer([positive]))),
    {ok, Pid} = dream_postgres_driver_sup:start_child(Pool, maps:merge(#{pool_size => 1,
                                                                        database => "test",
                                                                        user => "test",
                                                                        password => "password"},
                                                                      Settings)),
    put({pool_pid, Pool}, Pid),
    Pool.

stop_pool(Pool) ->
    ok = supervisor:terminate_child(dream_postgres_driver_sup, get({pool_pid, Pool})),
    ok = dream_postgres_driver_type_server:clear(Pool).

rows(Pool, Query) ->
    #{rows := Rows} = dream_postgres_driver:query(Query, [], #{pool => Pool}),
    Rows.

free_port() ->
    {ok, Listen} = gen_tcp:listen(0, []),
    {ok, Port} = inet:port(Listen),
    ok = gen_tcp:close(Listen),
    Port.

%% Accepts one connection, reads the startup message, logs the client in
%% (AuthenticationOk, ReadyForQuery), then calls Answer with the socket
%% when the first query comes. It stops on the message stop.
fake_server(Answer) ->
    Self = self(),
    Server = spawn_link(fun() ->
                                {ok, Listen} = gen_tcp:listen(0, [binary, {active, false},
                                                                  {ip, {127, 0, 0, 1}}]),
                                {ok, Port} = inet:port(Listen),
                                Self ! {fake_port, Port},
                                {ok, Socket} = gen_tcp:accept(Listen),
                                {ok, <<Size:32>>} = gen_tcp:recv(Socket, 4),
                                {ok, _Startup} = gen_tcp:recv(Socket, Size - 4),
                                ok = gen_tcp:send(Socket, [<<$R, 8:32, 0:32>>, <<$Z, 5:32, $I>>]),
                                {ok, _Query} = gen_tcp:recv(Socket, 0),
                                Answer(Socket),
                                receive stop -> ok end,
                                gen_tcp:close(Listen)
                        end),
    Port = receive {fake_port, P} -> P end,
    {Port, Server}.
