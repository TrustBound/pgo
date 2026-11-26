-module(dream_postgres_driver_statements_SUITE).

%% Named prepared statements (the default) and unnamed statements (the
%% pool setting prepared_statements => false, for a pooler in transaction
%% mode). After a schema change, a query in either mode gives the value of
%% the new type, with no error, and a write runs one time. The tests run on
%% each server of DREAM_POSTGRES_DRIVER_PORTS, or on the default test
%% server.

-compile(export_all).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

all() ->
    [{group, named}, {group, unnamed}, {group, named_only}].

groups() ->
    Both = [type_changes, insert_returning_after_change, new_column_after_change],
    [{named, [], Both},
     {unnamed, [], Both},
     {named_only, [], [second_run_binds_the_name, change_inside_transaction,
                       deallocated_statement, cache_size_and_close, reconnect_starts_empty]}].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(dream_postgres_driver),
    Ports = case os:getenv("DREAM_POSTGRES_DRIVER_PORTS") of
                false -> [5432];
                Text -> [list_to_integer(P) || P <- string:lexemes(Text, ",")]
            end,
    [{ports, Ports} | Config].

end_per_suite(_Config) ->
    application:stop(dream_postgres_driver),
    ok.

init_per_group(unnamed, Config) ->
    [{pools, start_pools(Config, #{prepared_statements => false})} | Config];
init_per_group(_Group, Config) ->
    [{pools, start_pools(Config, #{})} | Config].

end_per_group(_Group, Config) ->
    [ok = supervisor:terminate_child(dream_postgres_driver_sup, Pid) || {_, Pid} <- ?config(pools, Config)],
    ok.

start_pools(Config, Settings) ->
    [begin
         Pool = list_to_atom("statements_" ++ integer_to_list(erlang:unique_integer([positive]))),
         {ok, Pid} = dream_postgres_driver_sup:start_child(
                       Pool, maps:merge(#{pool_size => 1, port => Port, database => "test",
                                          user => "test", password => "password"}, Settings)),
         {Pool, Pid}
     end || Port <- ?config(ports, Config)].

pools(Config) ->
    [Pool || {Pool, _} <- ?config(pools, Config)].

%% A column type changes between two runs of the same query: to a type of
%% the same binary size, from a type with a codec to one without, and back.
%% The run after the change gives the value of the new type, with no error,
%% the same value as a new query text gives.
type_changes(Config) ->
    Changes = [{"int8", "5", "float8", "c::float8"},
               {"timestamp", "'2020-01-02 03:04:05'", "timestamptz", "c::timestamptz"},
               {"int8", "1600000000", "timestamp", "to_timestamp(c)::timestamp"},
               {"int8", "5", "aclitem", "'test=r/test'::aclitem"},
               {"aclitem", "'test=r/test'", "int8", "1"},
               {"int4", "7", "text", "c::text"}],
    [begin
         Table = table(Pool, ["c ", From], ["(", Value, ")"]),
         Sql = ["select c from ", Table],
         _ = rows(Pool, Sql),
         _ = rows(Pool, Sql),
         alter(Pool, Table, ["alter column c type ", To, " using ", Using]),
         Fresh = rows(Pool, [Sql, " where true"]),
         ?assertEqual({To, Fresh}, {To, rows(Pool, Sql)}),
         drop(Pool, Table)
     end || Pool <- pools(Config), {From, Value, To, Using} <- Changes].

%% an INSERT ... RETURNING whose returning column changed type inserts
%% exactly one row, and gives the new value with no error
insert_returning_after_change(Config) ->
    [begin
         Table = table(Pool, ["v int4, w aclitem default 'test=r/test'"], []),
         Sql = ["insert into ", Table, " (v) values (1) returning w"],
         ?assertEqual([{<<"test=r/test">>}], rows(Pool, Sql)),
         alter(Pool, Table, "alter column w drop default"),
         alter(Pool, Table, "alter column w type int8 using 1"),
         alter(Pool, Table, "alter column w set default 5"),
         ?assertEqual([{5}], rows(Pool, Sql)),
         ?assertEqual([{2}], rows(Pool, ["select count(*) from ", Table])),
         drop(Pool, Table)
     end || Pool <- pools(Config)].

new_column_after_change(Config) ->
    [begin
         Table = table(Pool, ["c aclitem"], ["('test=r/test')"]),
         Sql = ["select * from ", Table],
         ?assertEqual([{<<"test=r/test">>}], rows(Pool, Sql)),
         alter(Pool, Table, "add column d int4 default 3"),
         ?assertEqual([{<<"test=r/test">>, 3}], rows(Pool, Sql)),
         drop(Pool, Table)
     end || Pool <- pools(Config)].

%% the second run of a query sends no Parse: it binds the name
second_run_binds_the_name(Config) ->
    [begin
         Sql = ["select ", integer_to_list(erlang:unique_integer([positive]))],
         {Parses1, _} = counted({dream_postgres_driver_protocol, encode_parse_message, 3},
                                fun() -> rows(Pool, Sql) end),
         {Parses2, Rows} = counted({dream_postgres_driver_protocol, encode_parse_message, 3},
                                   fun() -> rows(Pool, Sql) end),
         ?assertEqual({1, 0}, {Parses1, Parses2}),
         ?assertMatch([{_}], Rows)
     end || Pool <- pools(Config)].

%% Inside a transaction, the server refuses the bind of a statement that a
%% schema change made stale (0A000), before the statement runs, and the
%% error aborts the transaction. The query gives that error. The next
%% query, after the transaction, prepares the statement again.
change_inside_transaction(Config) ->
    [begin
         Table = table(Pool, ["c int8"], ["(5)"]),
         Sql = ["select c from ", Table],
         ?assertEqual([{5}], rows(Pool, Sql)),
         alter(Pool, Table, "alter column c type float8"),
         Self = self(),
         %% the COMMIT of the aborted transaction rolls it back
         ?assertError(transaction_rolled_back,
                      dream_postgres_driver:transaction(
                        Pool,
                        fun() ->
                                First = dream_postgres_driver:query(Sql, [], #{}),
                                Next = dream_postgres_driver:query("select 1", [], #{}),
                                Self ! {results, First, Next}
                        end, #{})),
         Results = receive {results, F, N} -> {F, N} end,
         ?assertMatch({{error, {pgsql_error, #{code := <<"0A000">>}}},
                       {error, {pgsql_error, #{code := <<"25P02">>}}}}, Results),
         ?assertEqual([{5.0}], rows(Pool, Sql)),
         drop(Pool, Table)
     end || Pool <- pools(Config)].

%% a statement that the session deallocated (26000) is prepared again
deallocated_statement(Config) ->
    [begin
         Sql = ["select ", integer_to_list(erlang:unique_integer([positive])), " as n"],
         [{N}] = rows(Pool, Sql),
         #{command := deallocate} = dream_postgres_driver:query("deallocate all", [], #{pool => Pool}),
         ?assertEqual([{N}], rows(Pool, Sql))
     end || Pool <- pools(Config)].

%% the cache holds at most statement_cache_size statements, and the server
%% holds no more than that plus the query that reads the list
cache_size_and_close(Config) ->
    [begin
         Pool = list_to_atom("statements_small_" ++ integer_to_list(Port)),
         {ok, Pid} = dream_postgres_driver_sup:start_child(
                       Pool, #{pool_size => 1, port => Port, database => "test", user => "test",
                               password => "password", statement_cache_size => 2}),
         try
             [_ = rows(Pool, ["select ", integer_to_list(N)]) || N <- lists:seq(1, 5)],
             [{Count}] = rows(Pool, "select count(*) from pg_prepared_statements"),
             ?assert(Count =< 3)
         after
             ok = supervisor:terminate_child(dream_postgres_driver_sup, Pid)
         end
     end || Port <- ?config(ports, Config)].

%% a connection that the server ended connects again with an empty cache,
%% and its queries prepare their statements again
reconnect_starts_empty(Config) ->
    [begin
         Sql = "select 42",
         [{42}] = rows(Pool, Sql),
         {error, {socket_error, closed}} =
             dream_postgres_driver:query("select pg_terminate_backend(pg_backend_pid())", [],
                                         #{pool => Pool}),
         ?assertEqual([{42}], rows(Pool, Sql)),
         [{Count}] = rows(Pool, "select count(*) from pg_prepared_statements"),
         ?assertEqual(2, Count)
     end || Pool <- pools(Config)].

%% helpers

table(Pool, Columns, Values) ->
    Table = "statements_" ++ integer_to_list(erlang:unique_integer([positive])),
    #{command := create} = dream_postgres_driver:query(["create table ", Table, " (", Columns, ")"], [],
                                                       #{pool => Pool}),
    case Values of
        [] -> ok;
        _ -> #{command := insert} = dream_postgres_driver:query(["insert into ", Table, " values ", Values], [],
                                                                #{pool => Pool})
    end,
    Table.

alter(Pool, Table, Change) ->
    #{command := alter} = dream_postgres_driver:query(["alter table ", Table, " ", Change], [], #{pool => Pool}).

drop(Pool, Table) ->
    #{command := drop} = dream_postgres_driver:query(["drop table ", Table], [], #{pool => Pool}).

rows(Pool, Sql) ->
    case dream_postgres_driver:query(Sql, [], #{pool => Pool}) of
        #{rows := Rows} -> Rows;
        Other -> ct:fail({query_failed, iolist_to_binary(Sql), Other})
    end.

counted(MFA, Fun) ->
    erlang:trace_pattern(MFA, true, [call_count]),
    try
        Result = Fun(),
        {call_count, N} = erlang:trace_info(MFA, call_count),
        {N, Result}
    after
        erlang:trace_pattern(MFA, false, [call_count])
    end.
