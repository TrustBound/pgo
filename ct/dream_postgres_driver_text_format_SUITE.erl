-module(dream_postgres_driver_text_format_SUITE).

%% Values in text format: the decode option text_columns and the parameter
%% {text_format, Text}. A type with no codec goes through its text: aclitem
%% has no binary form at all, and ltree is read and sent as if no codec
%% knew it. The tests run on each server of DREAM_POSTGRES_DRIVER_PORTS
%% (see dream_postgres_driver_test_utils:version_pools/1), or on the
%% default test server.

-compile(export_all).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-define(RANDOM_VALUES, 1000).

all() ->
    [text_column_of_type_without_codec, binary_column_of_type_without_codec,
     text_parameter_of_type_without_codec, table_round_trip, text_column_null,
     text_parameter_of_known_type, text_parameter_refused_by_server,
     text_column_out_of_range, text_columns_no_reload, same_query_with_and_without,
     random_ltree_as_text].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(dream_postgres_driver),
    {ok, _} = dream_postgres_driver_sup:start_child(dream_postgres_driver_default,
                                                    #{pool_size => 1,
                                                      database => "test",
                                                      user => "test",
                                                      password => "password"}),
    Pools = dream_postgres_driver_test_utils:version_pools("text_format"),
    [#{command := create} = dream_postgres_driver:query("create extension if not exists ltree", [],
                                                        #{pool => Pool})
     || Pool <- Pools],
    [ok = dream_postgres_driver_test_utils:reload_types(Pool) || Pool <- Pools],
    [{pools, Pools} | Config].

end_per_suite(_Config) ->
    application:stop(dream_postgres_driver),
    dream_postgres_driver_test_utils:clear_types(dream_postgres_driver_default),
    ok.

%% aclitem has no send function: its only form is text
text_column_of_type_without_codec(Config) ->
    [?assertEqual([{1, <<"test=r/test">>, <<"a.b">>}],
                  rows(Pool, "select 1::int4, 'test=r/test'::aclitem, 'a.b'::ltree", [],
                       [{text_columns, [1]}]))
     || Pool <- pools(Config)].

%% without text_columns the server cannot send aclitem in binary
binary_column_of_type_without_codec(Config) ->
    [?assertMatch({error, {pgsql_error, #{code := <<"42883">>}}},
                  dream_postgres_driver:query("select 'test=r/test'::aclitem", [], #{pool => Pool}))
     || Pool <- pools(Config)].

text_parameter_of_type_without_codec(Config) ->
    [?assertEqual([{<<"test=r/test">>}],
                  rows(Pool, "select $1::aclitem::text", [{text_format, <<"test=r/test">>}], []))
     || Pool <- pools(Config)].

%% a table column of a type with no codec: insert with a text parameter,
%% select with a text column
table_round_trip(Config) ->
    [begin
         #{command := create} = query(Pool, "create temporary table text_format_acl (id int4, acl aclitem)"),
         #{command := insert} = dream_postgres_driver:query(
                                  "insert into text_format_acl (id, acl) values ($1, $2)",
                                  [7, {text_format, <<"test=arw/test">>}], #{pool => Pool}),
         ?assertEqual([{7, <<"test=arw/test">>}],
                      rows(Pool, "select id, acl from text_format_acl", [], [{text_columns, [1]}])),
         #{command := drop} = query(Pool, "drop table text_format_acl")
     end || Pool <- pools(Config)].

text_column_null(Config) ->
    [?assertEqual([{null, null}],
                  rows(Pool, "select null::aclitem, $1::aclitem", [null], [{text_columns, [0, 1]}]))
     || Pool <- pools(Config)].

%% the server reads the text with the input function of the inferred type
text_parameter_of_known_type(Config) ->
    [?assertEqual([{42, <<"[1,3)">>}],
                  rows(Pool, "select $1::int4, $2::int4range", [{text_format, <<" 42 ">>},
                                                                {text_format, <<"[1,2]">>}],
                       [{text_columns, [1]}]))
     || Pool <- pools(Config)].

text_parameter_refused_by_server(Config) ->
    [begin
         ?assertMatch({error, {pgsql_error, #{code := <<"22P02">>}}},
                      dream_postgres_driver:query("select $1::int4", [{text_format, <<"x">>}],
                                                  #{pool => Pool})),
         ?assertEqual([{1}], rows(Pool, "select 1", [], []))
     end || Pool <- pools(Config)].

text_column_out_of_range(Config) ->
    [begin
         ?assertEqual({error, {text_column_out_of_range, 2, 2}},
                      dream_postgres_driver:query("select 1, 2", [], #{pool => Pool,
                                                                       decode_opts => [{text_columns, [0, 2]}]})),
         ?assertEqual({error, {text_column_out_of_range, -1, 1}},
                      dream_postgres_driver:query("select 1", [], #{pool => Pool,
                                                                    decode_opts => [{text_columns, [-1]}]})),
         %% a statement with no result columns
         ?assertEqual({error, {text_column_out_of_range, 0, 0}},
                      dream_postgres_driver:query("set search_path = public", [],
                                                  #{pool => Pool, decode_opts => [{text_columns, [0]}]})),
         ?assertEqual([{1}], rows(Pool, "select 1", [], []))
     end || Pool <- pools(Config)].

%% a text column and a text parameter need no type info, so a type with
%% no codec does not load the types again
text_columns_no_reload(Config) ->
    erlang:trace_pattern({dream_postgres_driver_type_server, reload, 1}, true, [call_count]),
    try
        [?assertEqual([{<<"test=r/test">>}],
                      rows(Pool, "select $1::aclitem", [{text_format, <<"test=r/test">>}],
                           [{text_columns, [0]}]))
         || Pool <- pools(Config)],
        ?assertEqual({call_count, 0},
                     erlang:trace_info({dream_postgres_driver_type_server, reload, 1}, call_count))
    after
        erlang:trace_pattern({dream_postgres_driver_type_server, reload, 1}, false, [call_count])
    end.

%% the query cache keeps the parameter types of a query by its text: the
%% same text with and without text_columns gives each its own format
same_query_with_and_without(Config) ->
    [begin
         Sql = "select $1::int4range",
         ?assertEqual([{{{1, 3}, {true, false}}}], rows(Pool, Sql, [{{1, 2}, {true, true}}], [])),
         ?assertEqual([{<<"[1,3)">>}], rows(Pool, Sql, [{{1, 2}, {true, true}}], [{text_columns, [0]}])),
         ?assertEqual([{{{1, 3}, {true, false}}}], rows(Pool, Sql, [{{1, 2}, {true, true}}], []))
     end || Pool <- pools(Config)].

%% ltree read and sent through its text, as if no codec knew it: the text
%% of a text column is the ::text of the server, and that text sent back
%% as a text parameter gives the same ::text
random_ltree_as_text(Config) ->
    Seed = {46, 47, 48},
    ct:pal("seed ~p", [Seed]),
    rand:seed(exsss, Seed),
    Values = [dream_postgres_driver_type_support_SUITE:ltree_value() || _ <- lists:seq(1, ?RANDOM_VALUES)],
    [begin
         Mismatches = lists:append(
                        [begin
                             Literals = lists:join(", ", [["('", V, "'::ltree)"] || V <- Batch]),
                             Rows = rows(Pool, ["select v, v::text from (values ", Literals, ") t(v)"], [],
                                         [{text_columns, [0]}]),
                             [{Text, Expected} || {Text, Expected} <- Rows, Text =/= Expected]
                                 ++ [{Text, Back} || {Text, _} <- Rows,
                                                     [{Back}] <- [rows(Pool, "select $1::ltree::text",
                                                                       [{text_format, Text}], [])],
                                                     Back =/= Text]
                         end || Batch <- batches(Values, 100)]),
         ct:pal("~p: ~p ltree values as text, ~p mismatches", [Pool, length(Values), length(Mismatches)]),
         ?assertEqual([], Mismatches)
     end || Pool <- pools(Config)].

%% helpers

pools(Config) ->
    ?config(pools, Config).

query(Pool, Sql) ->
    dream_postgres_driver:query(Sql, [], #{pool => Pool}).

rows(Pool, Sql, Params, DecodeOpts) ->
    case dream_postgres_driver:query(Sql, Params, #{pool => Pool, decode_opts => DecodeOpts}) of
        #{rows := Rows} -> Rows;
        Other -> ct:fail({query_failed, iolist_to_binary(Sql), Other})
    end.

batches([], _Size) ->
    [];
batches(List, Size) when length(List) =< Size ->
    [List];
batches(List, Size) ->
    {Batch, Rest} = lists:split(Size, List),
    [Batch | batches(Rest, Size)].
