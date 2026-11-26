-module(dream_postgres_driver_readme_SUITE).

%% The examples of README.md. Each code block of the README is a copy of a
%% line range of this file (or of another file that the tests use), and
%% dream_snippets checks that the copy is byte for byte the same. Change an
%% example here, then copy it to the README.

-compile(export_all).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

all() ->
    [example_config, start_pool, child_spec, query_and_transaction, trace, listen_notify].

init_per_suite(Config) ->
    Config.

end_per_suite(_Config) ->
    application:stop(dream_postgres_driver),
    ok.

%% the config of README "Use" starts a pool on boot
example_config(_Config) ->
    {ok, [Terms]} = file:consult("../../../../config/example.config"),
    {dream_postgres_driver, Env} = lists:keyfind(dream_postgres_driver, 1, Terms),
    [ok = application:set_env(dream_postgres_driver, Key, Value) || {Key, Value} <- Env],
    try
        {ok, _} = application:ensure_all_started(dream_postgres_driver),
        ?assertMatch(#{rows := [{1}]}, dream_postgres_driver:query("select 1"))
    after
        application:stop(dream_postgres_driver),
        application:unset_env(dream_postgres_driver, pools)
    end.

start_pool(_Config) ->
    {ok, _} = application:ensure_all_started(dream_postgres_driver),
    {ok, _} = dream_postgres_driver:start_pool(dream_postgres_driver_default, #{pool_size => 1,
                                                                               host => "127.0.0.1",
                                                                               database => "test",
                                                                               user => "test",
                                                                               password => "password"}),
    ?assertMatch(#{rows := [{1}]}, dream_postgres_driver:query("select 1")).

%% a pool as a child of the supervisor of an application (this module is
%% that supervisor here)
child_spec(_Config) ->
    {ok, _} = application:ensure_all_started(dream_postgres_driver),
    {ok, Sup} = supervisor:start_link(?MODULE, []),
    Name = readme_child_pool,
    PoolConfig = #{pool_size => 1, database => "test", user => "test", password => "password"},
    ChildSpec = #{id => dream_postgres_driver_pool,
                  start => {dream_postgres_driver_pool, start_link, [Name, PoolConfig]},
                  shutdown => 1000},
    {ok, _} = supervisor:start_child(Sup, ChildSpec),
    ?assertMatch(#{rows := [{1}]}, dream_postgres_driver:query("select 1", [], #{pool => Name})),
    unlink(Sup),
    exit(Sup, shutdown).

init([]) ->
    {ok, {#{strategy => one_for_one}, []}}.

query_and_transaction(_Config) ->
    #{command := create} = dream_postgres_driver:query("create temporary table my_table (name text)"),
    #{command := select, rows := [{1}]} = dream_postgres_driver:query("select 1"),
    #{command := insert} =
        dream_postgres_driver:transaction(fun() ->
            dream_postgres_driver:query("insert into my_table (name) values ('Name 1')"),
            dream_postgres_driver:query("insert into my_table (name) values ('Name 2')")
        end),
    ?assertMatch(#{rows := [{2}]}, dream_postgres_driver:query("select count(*) from my_table")).

trace(_Config) ->
    {ok, _} = dream_postgres_driver:start_pool(traced_pool, #{pool_size => 1,
                                                             host => "127.0.0.1",
                                                             database => "test",
                                                             user => "test",
                                                             password => "password",
                                                             trace => true}),
    #{command := select, rows := [{1}]} = dream_postgres_driver:query("select 1", [], #{trace => true}),
    #{command := select} =
        dream_postgres_driver:transaction(fun() ->
            dream_postgres_driver:query("select 1")
        end, #{trace => true}),
    ?assertMatch(#{rows := [{1}]}, dream_postgres_driver:query("select 1", [], #{pool => traced_pool})).

listen_notify(_Config) ->
    {ok, Pid} = dream_postgres_driver_notifications:start_link(#{database => "test",
                                                                 user => "test",
                                                                 password => "password"}),
    {ok, Ref} = dream_postgres_driver_notifications:listen(Pid, <<"readme_channel">>),
    #{command := notify} = dream_postgres_driver:query("notify readme_channel, 'hello'"),
    receive
        {notification, Pid, Ref, <<"readme_channel">>, <<"hello">>} -> ok
    after 5000 ->
        ct:fail(no_notification)
    end.
