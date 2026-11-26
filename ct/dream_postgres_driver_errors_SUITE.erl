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
     pool_busy, connection_lost_during_query, server_ends_session,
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

unknown_host(_Config) ->
    ?assertEqual({error, {connect_failed, {socket_error, nxdomain}}},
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

%% the server ends the backend of a connection that is checked out: the
%% next query on that connection gets a socket error. The reason is closed
%% when the query reads the closed socket first, and einval when the
%% connection process got tcp_closed first and closed the port.
connection_lost_during_query(Config) ->
    [begin
         Pool = start_pool(#{port => Port, pool_size => 2}),
         try
             {ok, Ref, Conn} = dream_postgres_driver:checkout(Pool),
             try
                 #{rows := [{Pid}]} = dream_postgres_driver:query("select pg_backend_pid()", [], #{}, Conn),
                 #{rows := [{true}]} = dream_postgres_driver:query("select pg_terminate_backend($1)", [Pid],
                                                                   #{pool => Pool}),
                 ?assertMatch({error, {socket_error, Reason}} when Reason =:= closed; Reason =:= einval,
                              dream_postgres_driver:query("select 1", [], #{}, Conn))
             after
                 dream_postgres_driver:checkin(Ref, Conn)
             end
         after
             stop_pool(Pool)
         end
     end || Port <- ?config(ports, Config)].

%% the session of a pool query ends during the query
server_ends_session(Config) ->
    [begin
         Pool = start_pool(#{port => Port}),
         try
             ?assertEqual({error, {socket_error, closed}},
                          dream_postgres_driver:query("select pg_terminate_backend(pg_backend_pid())", [],
                                                      #{pool => Pool}))
         after
             stop_pool(Pool)
         end
     end || Port <- ?config(ports, Config)].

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

%% the first query of a new pool, which cannot connect. A short queue
%% target and interval make the pool give up on the checkout sooner.
query_on_new_pool(Settings) ->
    Pool = start_pool(maps:merge(#{queue_target => 10, queue_interval => 50}, Settings)),
    try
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
