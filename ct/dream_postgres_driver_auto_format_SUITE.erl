-module(dream_postgres_driver_auto_format_SUITE).

%% The format of each result column and parameter comes from its type: a
%% type with a codec is binary, a type with none (aclitem, or an extension
%% type that no codec knows) is text, with no option. The query cache keeps
%% the types of a statement, so a second run needs no describe, and it
%% forgets a statement that changed. The tests run on each server of
%% DREAM_POSTGRES_DRIVER_PORTS (see
%% dream_postgres_driver_test_utils:version_pools/1), or on the default
%% test server.

-compile(export_all).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

all() ->
    [column_without_codec, column_with_codec, mixed_row, array_without_codec,
     parameter_without_codec, parameter_without_codec_not_binary, null_parameter_without_codec,
     table_round_trip, cache_reused, schema_change_new_column, schema_change_text_column,
     column_type_changes, codec_less_column_gets_codec, column_count_change_with_text,
     statement_changed_after_insert, statement_changed_in_transaction].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(dream_postgres_driver),
    {ok, _} = dream_postgres_driver_sup:start_child(dream_postgres_driver_default,
                                                    #{pool_size => 1,
                                                      database => "test",
                                                      user => "test",
                                                      password => "password"}),
    Pools = dream_postgres_driver_test_utils:version_pools("auto_format"),
    [#{command := create} = dream_postgres_driver:query("create extension if not exists ltree", [],
                                                        #{pool => Pool})
     || Pool <- Pools],
    [ok = dream_postgres_driver_test_utils:reload_types(Pool) || Pool <- Pools],
    [{pools, Pools} | Config].

end_per_suite(_Config) ->
    application:stop(dream_postgres_driver),
    dream_postgres_driver_test_utils:clear_types(dream_postgres_driver_default),
    ok.

%% aclitem has no send function: it comes as its text
column_without_codec(Config) ->
    [?assertEqual([{<<"test=r/test">>}], rows(Pool, "select 'test=r/test'::aclitem", []))
     || Pool <- pools(Config)].

%% ltree has a codec: binary, and its term is its text
column_with_codec(Config) ->
    [?assertEqual([{<<"top.science">>}], rows(Pool, "select 'top.science'::ltree", []))
     || Pool <- pools(Config)].

mixed_row(Config) ->
    [?assertEqual([{1, <<"test=r/test">>, {{1, 3}, {true, false}}}],
                  rows(Pool, "select 1::int4, 'test=r/test'::aclitem, '[1,2]'::int4range", []))
     || Pool <- pools(Config)].

%% aclitem[] has the codec of arrays, but its elements have none
array_without_codec(Config) ->
    [?assertEqual([{<<"{test=r/test,NULL}">>}],
                  rows(Pool, "select array['test=r/test'::aclitem, null]", []))
     || Pool <- pools(Config)].

parameter_without_codec(Config) ->
    [?assertEqual([{<<"test=r/test">>}],
                  rows(Pool, "select $1::aclitem::text", [<<"test=r/test">>]))
     || Pool <- pools(Config)].

parameter_without_codec_not_binary(Config) ->
    [?assertMatch({error, #{error := unknown_oid}},
                  dream_postgres_driver:query("select $1::aclitem", [1], #{pool => Pool}))
     || Pool <- pools(Config)].

null_parameter_without_codec(Config) ->
    [?assertEqual([{null}], rows(Pool, "select $1::aclitem", [null])) || Pool <- pools(Config)].

table_round_trip(Config) ->
    [begin
         #{command := create} = query(Pool, "create temporary table auto_acl (id int4, acl aclitem)"),
         #{command := insert} = dream_postgres_driver:query(
                                  "insert into auto_acl (id, acl) values ($1, $2)",
                                  [7, <<"test=arw/test">>], #{pool => Pool}),
         ?assertEqual([{7, <<"test=arw/test">>}], rows(Pool, "select id, acl from auto_acl", [])),
         #{command := drop} = query(Pool, "drop table auto_acl")
     end || Pool <- pools(Config)].

%% the second run of a query with a column of a type with no codec uses
%% the cache: no describe of the statement, and no reload of the types
cache_reused(Config) ->
    [begin
         Sql = ["select 'test=r/test'::aclitem, ", integer_to_list(erlang:unique_integer([positive]))],
         {Describes1, Reloads1, Rows1} = counted(fun() -> rows(Pool, Sql, []) end),
         {Describes2, Reloads2, Rows2} = counted(fun() -> rows(Pool, Sql, []) end),
         ?assertEqual(Rows1, Rows2),
         %% describe of the statement and of the portal, then of the portal only
         ?assertEqual({2, 1}, {Describes1, Describes2}),
         ?assertEqual({1, 0}, {Reloads1, Reloads2})
     end || Pool <- pools(Config)].

%% a column added after the cache took the statement: the run gets both
%% columns, and the cache forgets the statement
schema_change_new_column(Config) ->
    [begin
         Table = unique_table(),
         #{command := create} = query(Pool, ["create table ", Table, " (a int4)"]),
         #{command := insert} = query(Pool, ["insert into ", Table, " values (1)"]),
         Sql = ["select * from ", Table],
         ?assertEqual([{1}], rows(Pool, Sql, [])),
         #{command := alter} = query(Pool, ["alter table ", Table, " add column b int8 default 2"]),
         ?assertEqual([{1, 2}], rows(Pool, Sql, [])),
         {Describes, _, Rows} = counted(fun() -> rows(Pool, Sql, []) end),
         ?assertEqual({2, [{1, 2}]}, {Describes, Rows}),
         #{command := drop} = query(Pool, ["drop table ", Table])
     end || Pool <- pools(Config)].

%% a column of a type with no codec added after the cache took the
%% statement: the cached bind asks for binary, the server refuses it once
%% (42883), the cache forgets the statement, and the next run has it as text
schema_change_text_column(Config) ->
    [begin
         Table = unique_table(),
         #{command := create} = query(Pool, ["create table ", Table, " (a int4)"]),
         #{command := insert} = query(Pool, ["insert into ", Table, " values (1)"]),
         Sql = ["select * from ", Table],
         ?assertEqual([{1}], rows(Pool, Sql, [])),
         #{command := alter} = query(Pool, ["alter table ", Table,
                                            " add column b aclitem default 'test=r/test'"]),
         ?assertMatch({error, {pgsql_error, #{code := <<"42883">>}}},
                      dream_postgres_driver:query(Sql, [], #{pool => Pool})),
         ?assertEqual([{1, <<"test=r/test">>}], rows(Pool, Sql, [])),
         #{command := drop} = query(Pool, ["drop table ", Table])
     end || Pool <- pools(Config)].

%% A column type that changes after the cache took the statement, to a type
%% of the same binary size (8 bytes with another meaning) and of another
%% size. The cached run must give the value of the new type: the same value
%% as a fresh describe of the same table gives.
column_type_changes(Config) ->
    Changes = [{"int8", "5", "float8", "c::float8"},
               {"timestamp", "'2020-01-02 03:04:05'", "timestamptz", "c::timestamptz"},
               {"int8", "1600000000", "timestamp", "to_timestamp(c)::timestamp"},
               {"float8", "1.5", "int8", "c::int8"},
               {"int4", "7", "int8", "c::int8"},
               {"int8", "7", "text", "c::text"},
               {"int4", "7", "numeric", "c::numeric"},
               {"text", "'top.a'", "ltree", "c::ltree"}],
    [begin
         Table = unique_table(),
         #{command := create} = query(Pool, ["create table ", Table, " (c ", From, ")"]),
         #{command := insert} = query(Pool, ["insert into ", Table, " values (", Value, ")"]),
         Sql = ["select c from ", Table],
         _ = rows(Pool, Sql, []),
         _ = rows(Pool, Sql, []),
         #{command := alter} = query(Pool, ["alter table ", Table, " alter column c type ", To,
                                            " using ", Using]),
         Fresh = rows(Pool, [Sql, " where true"], []),
         Cached = dream_postgres_driver:query(Sql, [], #{pool => Pool}),
         ct:pal("~p ~s -> ~s: fresh ~p, cached ~p", [Pool, From, To, Fresh, Cached]),
         ?assertEqual(#{rows => Fresh}, maps:with([rows], Cached)),
         #{command := drop} = query(Pool, ["drop table ", Table])
     end || Pool <- pools(Config), {From, Value, To, Using} <- Changes].

%% a column of a type with no codec (text format in the cache) that
%% changes to a type with a codec: the cached run gets the value as text,
%% so no row is decoded and the query gives statement_changed; the next
%% run works
codec_less_column_gets_codec(Config) ->
    [begin
         Table = unique_table(),
         #{command := create} = query(Pool, ["create table ", Table, " (c aclitem)"]),
         #{command := insert} = query(Pool, ["insert into ", Table, " values ('test=r/test')"]),
         Sql = ["select c from ", Table],
         ?assertEqual([{<<"test=r/test">>}], rows(Pool, Sql, [])),
         #{command := alter} = query(Pool, ["alter table ", Table, " alter column c type int8 using 1"]),
         {error, Error} = dream_postgres_driver:query(Sql, [], #{pool => Pool}),
         ?assertMatch(#{error := statement_changed, column := <<"c">>, oid := 20}, Error),
         ?assertEqual("The statement changed after the query cache took it: column c now has the type "
                      "with oid 20, which needs another format. Run the query again.",
                      lists:flatten(dream_postgres_driver:format_error(Error))),
         ?assertEqual([{1}], rows(Pool, Sql, [])),
         #{command := drop} = query(Pool, ["drop table ", Table])
     end || Pool <- pools(Config)].

%% a statement with one text column that gets another column: the cached
%% bind has one format code, which the server uses for every column, so
%% the new int4 column comes as text: statement_changed, and the next run
%% works
column_count_change_with_text(Config) ->
    [begin
         Table = unique_table(),
         #{command := create} = query(Pool, ["create table ", Table, " (c aclitem)"]),
         #{command := insert} = query(Pool, ["insert into ", Table, " values ('test=r/test')"]),
         Sql = ["select * from ", Table],
         ?assertEqual([{<<"test=r/test">>}], rows(Pool, Sql, [])),
         #{command := alter} = query(Pool, ["alter table ", Table, " add column d int4 default 3"]),
         ?assertMatch({error, #{error := statement_changed, column := <<"d">>, oid := 23}},
                      dream_postgres_driver:query(Sql, [], #{pool => Pool})),
         ?assertEqual([{<<"test=r/test">>, 3}], rows(Pool, Sql, [])),
         #{command := drop} = query(Pool, ["drop table ", Table])
     end || Pool <- pools(Config)].

%% statement_changed comes after the statement ran: the row of an
%% INSERT ... RETURNING stays in the table
statement_changed_after_insert(Config) ->
    [begin
         {Table, Sql} = returning_after_change(Pool),
         ?assertMatch({error, #{error := statement_changed, column := <<"w">>}},
                      dream_postgres_driver:query(Sql, [], #{pool => Pool})),
         ?assertEqual([{2}], rows(Pool, ["select count(*) from ", Table], [])),
         #{command := drop} = query(Pool, ["drop table ", Table])
     end || Pool <- pools(Config)].

%% inside a transaction, the transaction stays open and usable after
%% statement_changed, and the row is part of it
statement_changed_in_transaction(Config) ->
    [begin
         {Table, Sql} = returning_after_change(Pool),
         Count = dream_postgres_driver:transaction(
                   Pool,
                   fun() ->
                           {error, #{error := statement_changed}} = dream_postgres_driver:query(Sql, [], #{}),
                           #{rows := [{N}]} = dream_postgres_driver:query(["select count(*) from ", Table], [], #{}),
                           N
                   end, #{}),
         ?assertEqual(2, Count),
         ?assertEqual([{2}], rows(Pool, ["select count(*) from ", Table], [])),
         #{command := drop} = query(Pool, ["drop table ", Table])
     end || Pool <- pools(Config)].

%% a table and an INSERT ... RETURNING that the cache took with a column of
%% a type with no codec, which then changed to int8
returning_after_change(Pool) ->
    Table = unique_table(),
    #{command := create} = query(Pool, ["create table ", Table,
                                        " (v int4, w aclitem default 'test=r/test')"]),
    Sql = ["insert into ", Table, " (v) values (1) returning w"],
    ?assertEqual([{<<"test=r/test">>}], rows(Pool, Sql, [])),
    #{command := alter} = query(Pool, ["alter table ", Table, " alter column w drop default"]),
    #{command := alter} = query(Pool, ["alter table ", Table, " alter column w type int8 using 1"]),
    #{command := alter} = query(Pool, ["alter table ", Table, " alter column w set default 5"]),
    {Table, Sql}.

%% helpers

pools(Config) ->
    ?config(pools, Config).

unique_table() ->
    "auto_format_" ++ integer_to_list(erlang:unique_integer([positive])).

query(Pool, Sql) ->
    dream_postgres_driver:query(Sql, [], #{pool => Pool}).

rows(Pool, Sql, Params) ->
    case dream_postgres_driver:query(Sql, Params, #{pool => Pool}) of
        #{rows := Rows} -> Rows;
        Other -> ct:fail({query_failed, iolist_to_binary(Sql), Other})
    end.

%% the describes of a statement or a portal, and the reloads of the types,
%% during Fun
counted(Fun) ->
    Describe = {dream_postgres_driver_protocol, encode_describe_message, 2},
    Reload = {dream_postgres_driver_type_server, reload, 1},
    erlang:trace_pattern(Describe, true, [call_count]),
    erlang:trace_pattern(Reload, true, [call_count]),
    try
        Result = Fun(),
        {call_count, D} = erlang:trace_info(Describe, call_count),
        {call_count, R} = erlang:trace_info(Reload, call_count),
        {D, R, Result}
    after
        erlang:trace_pattern(Describe, false, [call_count]),
        erlang:trace_pattern(Reload, false, [call_count])
    end.
