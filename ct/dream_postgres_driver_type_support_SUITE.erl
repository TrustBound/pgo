-module(dream_postgres_driver_type_support_SUITE).

%% The types of the pgvector and ltree extensions, the exact text of a
%% numeric inside a range, a multirange or a composite (the decode option
%% numeric_as_text), the reload of the types for an oid with no codec, and
%% the error for a geometric value with a coordinate that is not finite.
%%
%% The group `versions' makes random values with a fixed seed (each test
%% prints its seed) and makes each value go through the driver in both
%% directions: the server reads an SQL expression and sends the value, the
%% driver decodes it, and then sends the decoded term back as a parameter.
%% The text that the server gives for the parameter must be the text that
%% it gives for the expression. The group runs on each server of
%% DREAM_POSTGRES_DRIVER_PORTS (see
%% dream_postgres_driver_test_utils:version_pools/1), or on the default
%% test server. Each server needs the extensions vector and ltree: the
%% images of test/docker/Dockerfile have them.

-compile(export_all).

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-define(TEXT, #{decode_opts => [numeric_as_text]}).
-define(RANDOM_VALUES, 1000).

all() ->
    [{group, pgvector}, {group, ltree}, {group, numeric_containers},
     {group, reload}, {group, codec_errors}, {group, non_finite}, {group, versions}].

groups() ->
    [{pgvector, [], [vector_decode, vector_encode, halfvec_decode, halfvec_encode,
                     sparsevec_decode, sparsevec_encode, sparsevec_unsorted_encode,
                     vector_array, vector_bad_terms, vector_domain]},
     {ltree, [], [ltree_decode, ltree_encode, lquery_round_trip, ltxtquery_round_trip,
                  ltree_array, ltree_bad_terms]},
     {numeric_containers, [], [numrange_text, numrange_default_unchanged, numrange_encode_text,
                               numrange_encode_bad_text, nummultirange_text,
                               composite_text, composite_default_unchanged, composite_encode_text,
                               anonymous_record_text, nested_composite_text,
                               array_of_ranges_text, array_of_composites_text,
                               numeric_array_encode_text, non_decimal_encode_text,
                               exponent_with_plus_sign,
                               range_domain_text]},
     {reload, [], [new_type_read_and_send, unknown_oid_after_reload,
                   unknown_oid_one_reload_for_many_columns, unknown_oid_parameter,
                   unknown_oid_null_parameter, unknown_oid_in_anonymous_record,
                   new_type_during_a_load,
                   load_is_atomic]},
     {codec_errors, [], [codec_error_texts, hstore_keys]},
    {non_finite, [], [point_nan, point_infinity, line_nan, lseg_nan, box_nan,
                       path_nan, polygon_infinity, circle_infinity, array_of_points_nan,
                       column_name_as_atom,
                       finite_values_unchanged]},
     {versions, [], [random_vector, random_halfvec, random_sparsevec,
                     random_ltree, random_lquery, random_ltxtquery,
                     random_numrange, random_nummultirange, random_composite,
                     random_numrange_array, random_anonymous_record,
                     random_numeric_array_encode, random_non_decimal_encode,
                     random_hstore, random_domain_over_composite, domains_over_enum_and_range]}].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(dream_postgres_driver),
    {ok, _} = dream_postgres_driver_sup:start_child(dream_postgres_driver_default,
                                                    #{pool_size => 1,
                                                      database => "test",
                                                      user => "test",
                                                      password => "password"}),
    prepare(dream_postgres_driver_default),
    Config.

end_per_suite(_Config) ->
    application:stop(dream_postgres_driver),
    dream_postgres_driver_test_utils:clear_types(dream_postgres_driver_default),
    ok.

init_per_group(versions, Config) ->
    Pools = dream_postgres_driver_test_utils:version_pools("type_support"),
    [prepare(Pool) || Pool <- Pools, Pool =/= dream_postgres_driver_default],
    %% hstore in a schema of its own, which is not in the search_path, so
    %% the send function of the type is ext.hstore_send as a regproc. Not
    %% on the default server: dream_postgres_driver_basic_SUITE makes
    %% hstore there in public.
    [begin
         [ok(query(Pool, Sql, [], #{})) || Sql <- ["create schema if not exists ext",
                                                   "create extension if not exists hstore schema ext"]],
         ok = dream_postgres_driver_test_utils:reload_types(Pool)
     end || Pool <- Pools, Pool =/= dream_postgres_driver_default],
    [{pools, Pools} | Config];
init_per_group(reload, Config) ->
    %% call_count counts the calls of every process
    erlang:trace_pattern({dream_postgres_driver_type_server, reload, 1}, true, [call_count]),
    Config;
init_per_group(_Group, Config) ->
    Config.

end_per_group(reload, _Config) ->
    erlang:trace_pattern({dream_postgres_driver_type_server, reload, 1}, false, [call_count]),
    ok;
end_per_group(_Group, _Config) ->
    ok.

%% the extensions and the composite types of the tests, then a reload, so
%% the tests do not depend on the reload of an unknown oid
prepare(Pool) ->
    [ok(query(Pool, Sql, [], #{}))
     || Sql <- ["create extension if not exists vector",
                "create extension if not exists ltree",
                "drop type if exists support_outer, support_pair, support_price cascade",
                "drop domain if exists support_embedding, support_price_range cascade",
                "drop type if exists support_street, support_address, support_feeling cascade",
                "create type support_street as (line1 text, num numeric)",
                "create type support_address as (street support_street, city text, zip int4, tags text[])",
                "create domain support_home as support_address check (value is null or (value).city is not null)",
                "create domain support_home_again as support_home",
                "create type support_feeling as enum ('calm', 'glad')",
                "create domain support_feeling_d as support_feeling",
                "create domain support_feeling_dd as support_feeling_d",
                "create type support_pair as (a numeric, b numeric(1000,20), c text, r numrange)",
                "create type support_outer as (p support_pair, n numeric[])",
                "create domain support_embedding as vector(3)",
                "create domain support_price_range as numrange",
                "create domain support_price_range_again as support_price_range"]],
    ok = dream_postgres_driver_test_utils:reload_types(Pool).

ok(#{command := _}) ->
    ok.

%% pgvector, fixed values

f4(Floats) -> << <<F:32/float>> || F <- Floats >>.
f2(Floats) -> << <<F:16/float>> || F <- Floats >>.
i4(Ints) -> << <<I:32>> || I <- Ints >>.

vector_decode(_Config) ->
    ?assertEqual([{f4([1.0, -2.5, 0.0])}], rows("select '[1,-2.5,0]'::vector")).

vector_encode(_Config) ->
    ?assertEqual([{<<"[1,-2.5,0.125]">>}], rows("select $1::vector::text", [f4([1, -2.5, 0.125])])).

halfvec_decode(_Config) ->
    %% 0.1 is not a float2: the server keeps the nearest one
    ?assertEqual([{f2([1.0, 2.5, 0.1])}], rows("select '[1,2.5,0.1]'::halfvec")).

halfvec_encode(_Config) ->
    ?assertEqual([{<<"[1,-2.5,65504]">>}], rows("select $1::halfvec::text", [f2([1.0, -2.5, 65504])])).

sparsevec_decode(_Config) ->
    ?assertEqual([{{sparse_vector, 5, i4([0, 2]), f4([1.5, 2.0])}, {sparse_vector, 3, <<>>, <<>>}}],
                 rows("select '{1:1.5,3:2}/5'::sparsevec, '{}/3'::sparsevec")).

sparsevec_encode(_Config) ->
    ?assertEqual([{<<"{1:1.5,3:2}/5">>}],
                 rows("select $1::sparsevec::text", [{sparse_vector, 5, i4([0, 2]), f4([1.5, 2])}])).

%% pgvector wants the indices in increasing order, and the encode sends
%% them as they are: the server refuses the wrong order
sparsevec_unsorted_encode(_Config) ->
    ?assertMatch({error, {pgsql_error, #{code := <<"22000">>}}},
                 dream_postgres_driver:query("select $1::sparsevec",
                                             [{sparse_vector, 4, i4([3, 1]), f4([-1.0, 1.0])}])).

vector_array(_Config) ->
    Value = [f4([1.0, 2.0]), null, f4([3.0, 4.0])],
    ?assertEqual([{Value}], rows("select array['[1,2]'::vector, null, '[3,4]'::vector]")),
    ?assertEqual([{<<"{\"[1,2]\",NULL,\"[3,4]\"}">>}], rows("select $1::vector[]::text", [Value])).

vector_bad_terms(_Config) ->
    [?assertMatch({error, #{error := badarg_encoding, value := Term}},
                  dream_postgres_driver:query(["select $1::", Type], [Term]))
     || {Type, Term} <- [{"vector", [1.0, 2.0]},
                         {"vector", <<1, 2, 3>>},
                         {"vector", binary:copy(<<0:32>>, 16#8000)},
                         {"halfvec", <<1>>},
                         {"halfvec", [1.0]},
                         {"sparsevec", f4([1.0])},
                         {"sparsevec", {sparse_vector, 3, i4([0, 1]), f4([1.0])}},
                         {"sparsevec", {sparse_vector, 3, <<0, 0, 0>>, <<0, 0, 0>>}},
                         {"sparsevec", {sparse_vector, -1, <<>>, <<>>}}]],
    %% a vector that pgvector refuses gets the error of pgvector
    ?assertMatch({error, {pgsql_error, #{code := <<"22000">>}}},
                 dream_postgres_driver:query("select $1::vector", [<<>>])),
    ?assertMatch({error, {pgsql_error, #{code := <<"22000">>}}},
                 dream_postgres_driver:query("select $1::vector", [<<16#7FC00000:32>>])),
    ?assertEqual([{1}], rows("select 1")).

vector_domain(_Config) ->
    ?assertEqual([{f4([1.0, 2.0, 3.0])}], rows("select '[1,2,3]'::support_embedding")),
    ?assertEqual([{<<"[1,2,3]">>}], rows("select $1::support_embedding::text", [f4([1, 2, 3])])).

%% ltree, fixed values

ltree_decode(_Config) ->
    ?assertEqual([{<<"Top.Science.Astronomy">>, <<>>}],
                 rows("select 'Top.Science.Astronomy'::ltree, ''::ltree")).

ltree_encode(_Config) ->
    ?assertEqual([{true, <<"a.b-c.d_e">>}],
                 rows("select $1::ltree <@ 'a'::ltree, $1::ltree::text", [<<"a.b-c.d_e">>])).

lquery_round_trip(_Config) ->
    [{Query}] = rows("select '*.!foo@|bar*{1,2}.baz%'::lquery"),
    ?assertEqual(rows("select '*.!foo@|bar*{1,2}.baz%'::lquery::text"),
                 rows("select $1::lquery::text", [Query])).

ltxtquery_round_trip(_Config) ->
    [{Query}] = rows("select 'Europe & (Russia* | !Asia@)'::ltxtquery"),
    ?assertEqual(rows("select 'Europe & (Russia* | !Asia@)'::ltxtquery::text"),
                 rows("select $1::ltxtquery::text", [Query])),
    ?assertEqual([{true}], rows("select 'Europe.Russia'::ltree @ $1::ltxtquery", [Query])).

ltree_array(_Config) ->
    ?assertEqual([{[<<"a.b">>, null]}], rows("select array['a.b'::ltree, null]")),
    ?assertEqual([{<<"{a.b,NULL}">>}], rows("select $1::ltree[]::text", [[<<"a.b">>, null]])).

ltree_bad_terms(_Config) ->
    ?assertMatch({error, #{error := badarg_encoding}},
                 dream_postgres_driver:query("select $1::ltree", [1])),
    %% a text that ltree refuses gets the error of ltree
    ?assertMatch({error, {pgsql_error, #{code := <<"42601">>}}},
                 dream_postgres_driver:query("select $1::ltree", [<<"a..b">>])),
    ?assertEqual([{1}], rows("select 1")).

%% numeric inside ranges, multiranges and composites, fixed values

numrange_text(_Config) ->
    ?assertEqual([{{{<<"1.50">>, <<"12345678901234567890.123456789">>}, {true, false}},
                   {{unbound, <<"-0.00010">>}, {false, true}},
                   empty}],
                 rows("select numrange(1.50, 12345678901234567890.123456789), "
                      "numrange(null, -0.00010, '(]'), 'empty'::numrange", [], ?TEXT)).

numrange_default_unchanged(_Config) ->
    ?assertEqual([{{{1.5, 2.5}, {true, false}}, {1.5, 2.5, <<"x">>, null}}],
                 rows("select numrange(1.50, 2.5), row(1.50, 2.5, 'x', null)::support_pair")).

%% a binary bound is the exact text of the number, in binary form
numrange_encode_text(_Config) ->
    Range = {{<<"1.50">>, <<"12345678901234567890.123456789">>}, {true, false}},
    ?assertEqual([{<<"[1.50,12345678901234567890.123456789)">>}],
                 rows("select $1::numrange::text", [Range])),
    ?assertEqual([{<<"[-0.001,1000.5]">>}],
                 rows("select $1::numrange::text", [{{<<" -1e-3 ">>, <<"1_000.5">>}, {true, true}}])),
    ?assertEqual([{<<"(-Infinity,Infinity)">>}],
                 rows("select $1::numrange::text", [{{<<"-Infinity">>, <<"inf">>}, {false, false}}])).

numrange_encode_bad_text(_Config) ->
    [?assertMatch({error, #{error := badarg_encoding, value := Text}},
                  dream_postgres_driver:query("select $1::numrange", [{{Text, <<"2">>}, {true, false}}]))
     || Text <- [<<"abc">>, <<"0x">>, <<"0x1.5">>, <<"0xg">>, <<"0b102">>, <<"0o8">>,
                 <<"0x__1">>, <<"0x1_">>, <<"1__0">>, <<"_1">>, <<"1e">>, <<".">>, <<"">>, <<"1.2.3">>]],
    ?assertEqual([{1}], rows("select 1")).

nummultirange_text(_Config) ->
    ?assertEqual([{[{{<<"1.50">>, <<"2.000">>}, {true, false}}, {{<<"3">>, unbound}, {true, false}}]}],
                 rows("select nummultirange(numrange(1.50, 2.000), numrange(3, null))", [], ?TEXT)),
    ?assertEqual([{<<"{[1.50,2.000),[3,)}">>}],
                 rows("select $1::nummultirange::text",
                      [[{{<<"1.50">>, <<"2.000">>}, {true, false}}, {{<<"3">>, unbound}, {true, false}}]])).

composite_text(_Config) ->
    ?assertEqual([{{<<"1.50">>, <<"2.50000000000000000000">>, <<"x">>,
                    {{<<"0.1">>, <<"0.20">>}, {true, false}}}}],
                 rows("select row(1.50, 2.5, 'x', numrange(0.1, 0.20))::support_pair", [], ?TEXT)).

composite_default_unchanged(_Config) ->
    ?assertEqual([{{1.5, 2.5, null, {{0.1, 0.2}, {true, false}}}}],
                 rows("select row(1.50, 2.5, null, numrange(0.1, 0.20))::support_pair")).

composite_encode_text(_Config) ->
    Value = {<<"123456789012345678901234567890.5">>, <<"1.5">>, <<"a \"b\", c">>,
             {{<<"1">>, <<"2.50">>}, {true, false}}},
    ?assertEqual([{<<"(123456789012345678901234567890.5,1.50000000000000000000,\"a \"\"b\"\", c\",\"[1,2.50)\")">>}],
                 rows("select $1::support_pair::text", [Value])).

%% an anonymous record has no field types in its type info
anonymous_record_text(_Config) ->
    ?assertEqual([{{<<"1.50">>, 2, {{<<"1.0">>, <<"2">>}, {true, false}}, null}}],
                 rows("select row(1.50, 2, numrange(1.0, 2), null::numeric)", [], ?TEXT)),
    ?assertEqual([{{1.5, 2}}], rows("select row(1.50, 2)")).

nested_composite_text(_Config) ->
    ?assertEqual([{{{<<"1.0">>, null, null, null}, [<<"2.50">>, null]}}],
                 rows("select row(row(1.0, null, null, null)::support_pair, "
                      "array[2.50, null])::support_outer", [], ?TEXT)),
    Value = {{<<"1.0">>, null, null, null}, [<<"2.50">>, null]},
    ?assertEqual([{<<"(\"(1.0,,,)\",\"{2.50,NULL}\")">>}],
                 rows("select $1::support_outer::text", [Value])).

array_of_ranges_text(_Config) ->
    Value = [{{<<"1.50">>, <<"2">>}, {true, false}}, null, empty],
    ?assertEqual([{Value}],
                 rows("select array[numrange(1.50, 2), null, 'empty']", [], ?TEXT)),
    ?assertEqual([{<<"{\"[1.50,2)\",NULL,empty}">>}],
                 rows("select $1::numrange[]::text", [Value])).

array_of_composites_text(_Config) ->
    Value = [{<<"1.50">>, null, <<"x">>, null}, null],
    ?assertEqual([{Value}],
                 rows("select array[row(1.50, null, 'x', null)::support_pair, null]", [], ?TEXT)),
    ?assertEqual([{<<"{\"(1.50,,x,)\",NULL}">>}],
                 rows("select $1::support_pair[]::text", [Value])).

%% the elements of a numeric array are exact too
numeric_array_encode_text(_Config) ->
    ?assertEqual([{<<"{1.50,NULL,NaN,-Infinity,0.000,123456789012345678901234567890}">>}],
                 rows("select $1::numeric[]::text",
                      [[<<"1.50">>, null, <<"nan">>, <<"-inf">>, <<"-0.000">>,
                        <<"123456789012345678901234567890">>]])).

%% the integer forms of PostgreSQL 16 and later, as a plain numeric
%% parameter (text) accepts them
non_decimal_encode_text(_Config) ->
    ?assertEqual([{<<"[31,4095]">>, <<"{-15,165,0}">>}],
                 rows("select $1::numrange::text, $2::numeric[]::text",
                      [{{<<"0x1F">>, <<" 0XFF_F ">>}, {true, true}},
                       [<<"-0o17">>, <<"0b_1010_0101">>, <<"+0x0">>]])).

range_domain_text(_Config) ->
    ?assertEqual([{{{<<"1.50">>, <<"2">>}, {true, false}}}],
                 rows("select numrange(1.50, 2)::support_price_range", [], ?TEXT)).

%% the reload of the types

%% a type made after the pool loaded its types works without a restart,
%% after one reload
new_type_read_and_send(_Config) ->
    Type = ["support_mood_", integer_to_list(erlang:unique_integer([positive]))],
    ok(query(dream_postgres_driver_default, ["create type ", Type, " as enum ('happy', 'sad')"], [], #{})),
    reset_reloads(),
    ?assertEqual([{<<"sad">>}], rows(["select 'sad'::", Type])),
    ?assertEqual([{<<"happy">>}], rows(["select $1::", Type, "::text"], [<<"happy">>])),
    ?assertEqual(1, reloads()).

%% pg_node_tree has a send function and no codec
unknown_oid_after_reload(_Config) ->
    reset_reloads(),
    ?assertEqual({error, #{error => unknown_oid,
                           module => dream_postgres_driver_protocol,
                           oid => 194,
                           column => <<"ev_action">>}},
                 dream_postgres_driver:query("select ev_action from pg_rewrite limit 1")),
    ?assertEqual(1, reloads()),
    ?assertEqual("No codec for the type with oid 194, also after the types were loaded again",
                 lists:flatten(dream_postgres_driver:format_error(
                                 #{error => unknown_oid, module => dream_postgres_driver_protocol,
                                   oid => 194}))),
    %% the connection stays usable
    ?assertEqual([{1}], rows("select 1")).

unknown_oid_one_reload_for_many_columns(_Config) ->
    reset_reloads(),
    ?assertMatch({error, #{error := unknown_oid, oid := 194}},
                 dream_postgres_driver:query("select ev_action, ev_qual, ev_action from pg_rewrite limit 1")),
    ?assertEqual(1, reloads()).

unknown_oid_parameter(_Config) ->
    reset_reloads(),
    ?assertMatch({error, #{error := unknown_oid, oid := 194}},
                 dream_postgres_driver:query("select $1::pg_node_tree is null", [<<"x">>])),
    ?assertEqual(1, reloads()),
    ?assertEqual([{1}], rows("select 1")).

%% a NULL needs no codec
unknown_oid_null_parameter(_Config) ->
    reset_reloads(),
    ?assertEqual([{true}], rows("select $1::pg_node_tree is null", [null])),
    ?assertEqual(1, reloads()).

%% A type made while a load of the types is running: the load read pg_type
%% before the commit and ends after the query of the new type asked for a
%% reload. That reload must still load the types. Before the fix, the type
%% server skipped a request that was older than the end of the last load,
%% so the query got unknown_oid. The gate module holds the load after it
%% read pg_type, so the order is the same in each run.
new_type_during_a_load(_Config) ->
    Pool = support_race,
    Modules = application:get_env(pg_types, modules, []),
    application:set_env(pg_types, modules, Modules ++ [dream_postgres_driver_test_gate_type]),
    {ok, Pid} = dream_postgres_driver_sup:start_child(Pool, #{pool_size => 2,
                                                              database => "test",
                                                              user => "test",
                                                              password => "password"}),
    try
        ?assertEqual([{1}], rows_on(Pool, "select 1", [], #{})),
        Self = self(),
        %% 1. a load starts and reads pg_type, then waits at the gate
        dream_postgres_driver_test_gate_type:close(),
        spawn_link(fun() -> ok = dream_postgres_driver_test_utils:reload_types(Pool),
                            Self ! first_load_done end),
        TypeServer = receive {gate_waiting, Waiting} -> Waiting end,
        %% 2. the type is committed after that read
        Type = ["support_race_", integer_to_list(os:system_time(microsecond))],
        ok(query(dream_postgres_driver_default, ["create type ", Type, " as enum ('a')"], [], #{})),
        %% 3. a query of the type asks for a reload while the load waits
        spawn_link(fun() -> Self ! {read, query(Pool, ["select 'a'::", Type], [], #{})} end),
        wait_for_message(TypeServer),
        %% 4. the first load ends, then the reload of the query
        dream_postgres_driver_test_gate_type:open(TypeServer),
        receive first_load_done -> ok end,
        Result = receive {read, R} -> R end,
        ?assertMatch(#{rows := [{<<"a">>}]}, Result)
    after
        ok = supervisor:terminate_child(dream_postgres_driver_sup, Pid),
        application:set_env(pg_types, modules, Modules),
        persistent_term:erase(dream_postgres_driver_test_gate_type)
    end.

%% A query that runs during a load must see the whole old map or the whole
%% new map, never a part. A reader spins on the type table while a new
%% pool loads its types. It reads the entry of daterange (3912) and then
%% the entry of its subtype date (1082), and the reverse. Entries are only
%% added during a load, so "the first is there and the second is not"
%% proves that a reader saw a part of the map. Before the fix, pg_types
%% inserted the entries one at a time, and a daterange could decode
%% before date was in the map (unknown_oid for date).
load_is_atomic(_Config) ->
    Runs = 30,
    Counts = [partial_views_during_pool_start() || _ <- lists:seq(1, Runs)],
    Partial = length([C || C <- Counts, C > 0]),
    ct:pal("~p pool starts, ~p with a partial view of the type map (~p partial reads)",
           [Runs, Partial, lists:sum(Counts)]),
    ?assertEqual(0, Partial).

partial_views_during_pool_start() ->
    Pool = support_atomic,
    Self = self(),
    Reader = spawn_link(fun() -> Self ! {partial, spin(Pool, 0)} end),
    {ok, Pid} = dream_postgres_driver_sup:start_child(Pool, #{pool_size => 1,
                                                              database => "test",
                                                              user => "test",
                                                              password => "password"}),
    try
        ?assertEqual([{1}], rows_on(Pool, "select 1", [], #{})),
        Reader ! stop,
        receive {partial, Count} -> Count end
    after
        ok = supervisor:terminate_child(dream_postgres_driver_sup, Pid),
        %% the entries of a stopped pool stay in the table, and the next
        %% start of the pool removes them one at a time; remove them here,
        %% before the reader of the next run starts
        ok = dream_postgres_driver_type_server:clear(Pool)
    end.

spin(Pool, Count) ->
    receive
        stop -> Count
    after 0 ->
        Partial = [true || {First, Second} <- [{3912, 1082}, {1082, 3912}],
                           pg_types:lookup_type_info(Pool, First) =/= unknown_oid,
                           pg_types:lookup_type_info(Pool, Second) =:= unknown_oid],
        spin(Pool, Count + length(Partial))
    end.

%% waits until the reload request of the query is in the mailbox of the
%% type server
wait_for_message(Pid) ->
    case erlang:process_info(Pid, message_queue_len) of
        {message_queue_len, N} when N > 0 ->
            ok;
        _ ->
            timer:sleep(5),
            wait_for_message(Pid)
    end.

%% a field of an anonymous record with a type that has no codec
unknown_oid_in_anonymous_record(_Config) ->
    ?assertMatch({error, #{error := unknown_oid, oid := 194, column := <<"row">>}},
                 dream_postgres_driver:query("select row(ev_action) from pg_rewrite limit 1")).

exponent_with_plus_sign(_Config) ->
    ?assertEqual([{<<"{100,0.25}">>}],
                 rows("select $1::numeric[]::text", [[<<"1e+2">>, <<"25e-2">>]])).

%% the message of a badarg_encoding error has the type spec of the codec
codec_error_texts(_Config) ->
    [begin
         {error, Error} = dream_postgres_driver:query(["select $1::", Type], [Term]),
         Text = lists:flatten(dream_postgres_driver:format_error(Error)),
         ?assertNotEqual(nomatch, string:find(Text, Spec), {Type, Text})
     end || {Type, Term, Spec} <- [{"vector", [1.0], "binary() of float4"},
                                   {"ltree", 1, "binary()"},
                                   {"point", 1, "the term of the pg_types module"},
                                   {"numeric[]", [<<"x">>], "number() | 'NaN'"},
                                   {"support_pair", {1}, "tuple()"}]].

%% an hstore key or value can be a binary, a string or an atom. The
%% extension is dropped again: dream_postgres_driver_basic_SUITE makes it.
hstore_keys(_Config) ->
    #{command := create} = dream_postgres_driver:query("create extension if not exists hstore"),
    ok = dream_postgres_driver_test_utils:reload_types(dream_postgres_driver_default),
    try
        ?assertEqual([{<<"\"a\"=>\"1\", \"b\"=>\"2\", \"c\"=>NULL">>}],
                     rows("select $1::hstore::text", [#{"a" => "1", b => <<"2">>, <<"c">> => null}])),
        {error, Error} = dream_postgres_driver:query("select $1::hstore", [[x]]),
        ?assertNotEqual(nomatch, string:find(lists:flatten(dream_postgres_driver:format_error(Error)),
                                             "#{binary() | string() | atom()"))
    after
        dream_postgres_driver:query("drop extension hstore")
    end.

%% geometric values with a coordinate that is not finite

point_nan(_Config) ->
    non_finite("select point('NaN'::float8, 1) as v", <<"point">>).

point_infinity(_Config) ->
    non_finite("select point('-Infinity'::float8, 1) as v", <<"point">>).

line_nan(_Config) ->
    non_finite("select '{NaN,1,2}'::line as v", <<"line">>).

lseg_nan(_Config) ->
    non_finite("select lseg(point('NaN', 0), point(1, 1)) as v", <<"lseg">>).

box_nan(_Config) ->
    non_finite("select box(point('NaN', 0), point(1, 1)) as v", <<"box">>).

path_nan(_Config) ->
    non_finite("select '[(0,0),(NaN,1)]'::path as v", <<"path">>).

polygon_infinity(_Config) ->
    non_finite("select '((0,0),(Infinity,1),(1,0))'::polygon as v", <<"polygon">>).

circle_infinity(_Config) ->
    non_finite("select '<(0,0),Infinity>'::circle as v", <<"circle">>).

array_of_points_nan(_Config) ->
    non_finite("select array[point(1, 1), point('NaN', 0)] as v", <<"point">>).

column_name_as_atom(_Config) ->
    ?assertMatch({error, #{error := badarg_decoding, column := location}},
                 dream_postgres_driver:query("select point('NaN', 1) as location", [],
                                             #{decode_opts => [column_name_as_atom]})).

finite_values_unchanged(_Config) ->
    ?assertEqual([{#{x => 1.0, y => 2.0},
                   #{a => 1.0, b => -1.0, c => 0.0},
                   #{point1 => #{x => 0.0, y => 0.0}, point2 => #{x => 1.0, y => 1.0}},
                   #{point1 => #{x => 1.0, y => 1.0}, point2 => #{x => 0.0, y => 0.0}},
                   #{open => true, points => [#{x => 0.0, y => 0.0}, #{x => 1.0, y => 1.0}]},
                   #{vertices => [#{x => 0.0, y => 0.0}, #{x => 1.0, y => 1.0}, #{x => 1.0, y => 0.0}]},
                   #{center => #{x => 0.0, y => 0.0}, radius => 2.0}}],
                 rows("select point(1, 2), '{1,-1,0}'::line, lseg(point(0,0), point(1,1)), "
                      "box(point(0,0), point(1,1)), '[(0,0),(1,1)]'::path, "
                      "'((0,0),(1,1),(1,0))'::polygon, '<(0,0),2>'::circle")).

non_finite(Query, Type) ->
    non_finite(Query, Type, <<"v">>).

%% the queries name their column v
non_finite(Query, Type, Column) ->
    ?assertMatch({error, #{error := badarg_decoding,
                           reason := non_finite_coordinate,
                           type := Type,
                           column := Column}},
                 dream_postgres_driver:query(Query)),
    {error, Error} = dream_postgres_driver:query(Query),
    ?assertEqual("Error decoding column " ++ binary_to_list(Column) ++ " of type " ++ binary_to_list(Type)
                 ++ ". A coordinate is NaN or infinite, which an Erlang float cannot hold.",
                 lists:flatten(dream_postgres_driver:format_error(Error))),
    %% the connection stays usable
    ?assertEqual([{1}], rows("select 1")).

%% random values on each version

random_vector(Config) ->
    seed(Config, {1, 2, 3}),
    Values = [random_float_list(random_dimensions(), fun random_float4/0) || _ <- seq()],
    round_trips(Config, "vector", [vector_literal(V) || V <- Values], [f4(V) || V <- Values]).

random_halfvec(Config) ->
    seed(Config, {4, 5, 6}),
    Values = [random_float_list(random_dimensions(), fun random_float2/0) || _ <- seq()],
    round_trips(Config, "halfvec", [vector_literal(V) || V <- Values], [f2(V) || V <- Values]).

random_sparsevec(Config) ->
    seed(Config, {7, 8, 9}),
    Values = [sparsevec_value() || _ <- seq()],
    round_trips(Config, "sparsevec", [sparsevec_literal(V) || V <- Values],
                [{sparse_vector, D, i4([I - 1 || {I, _} <- E]), f4([F || {_, F} <- E])}
                 || {sparse_vector, D, E} <- Values]).

random_ltree(Config) ->
    seed(Config, {10, 11, 12}),
    Values = [ltree_value() || _ <- seq()],
    round_trips(Config, "ltree", [quote(V) || V <- Values], Values).

random_lquery(Config) ->
    seed(Config, {13, 14, 15}),
    round_trips(Config, "lquery", [quote(lquery_value()) || _ <- seq()], none).

random_ltxtquery(Config) ->
    seed(Config, {16, 17, 18}),
    round_trips(Config, "ltxtquery", [quote(ltxtquery_expression(3)) || _ <- seq()], none).

random_numrange(Config) ->
    seed(Config, {19, 20, 21}),
    round_trips(Config, "numrange", [numrange_expression() || _ <- seq()], none, ?TEXT).

random_nummultirange(Config) ->
    seed(Config, {22, 23, 24}),
    Expressions = [["nummultirange(", lists:join(", ", [numrange_expression() || _ <- lists:seq(1, rand:uniform(5) - 1)]), ")"]
                   || _ <- seq()],
    round_trips(Config, "nummultirange", Expressions, none, ?TEXT).

random_composite(Config) ->
    seed(Config, {25, 26, 27}),
    Expressions = [["row(", random_numeric_or_null(), ", ", random_typmod_numeric_or_null(), ", ",
                    random_text_or_null(), ", ", numrange_expression(), ")::support_pair"]
                   || _ <- seq()],
    round_trips(Config, "support_pair", Expressions, none, ?TEXT),
    Outer = [["row(", E, ", array[", random_numeric_or_null(), ", ", random_numeric_or_null(), "])"]
             || E <- lists:sublist(Expressions, ?RANDOM_VALUES div 4)],
    round_trips(Config, "support_outer", Outer, none, ?TEXT).

random_numrange_array(Config) ->
    seed(Config, {28, 29, 30}),
    Expressions = [["array[", lists:join(", ", [case rand:uniform(5) of
                                                     1 -> "null";
                                                     _ -> numrange_expression()
                                                 end || _ <- lists:seq(1, rand:uniform(4))]), "]"]
                   || _ <- lists:seq(1, ?RANDOM_VALUES div 4)],
    round_trips(Config, "numrange[]", Expressions, none, ?TEXT),
    Composites = [["array[row(", random_numeric_or_null(), ", null, null, ", numrange_expression(),
                   ")::support_pair, null]"] || _ <- lists:seq(1, ?RANDOM_VALUES div 4)],
    round_trips(Config, "support_pair[]", Composites, none, ?TEXT).

%% an anonymous record cannot be a parameter, so only the decode: each
%% field is the text of the server
random_anonymous_record(Config) ->
    seed(Config, {31, 32, 33}),
    Pairs = [{random_numeric(), random_numeric()} || _ <- seq()],
    [begin
         Mismatches = lists:append(
                        [[{Row, Text} || {Row, Text} <- [{R, {T1, T2}} || {R, T1, T2} <- Rows],
                                         Row =/= Text]
                         || Batch <- batches(Pairs, 100),
                            Rows <- [rows_on(Pool,
                                             ["select row(a, b), a::text, b::text from (values ",
                                              lists:join(", ", [["(", A, ", ", B, ")"] || {A, B} <- Batch]),
                                              ") t(a, b)"], [], ?TEXT)]]),
         ct:pal("~p: ~p anonymous records decoded, ~p mismatches", [Pool, length(Pairs), length(Mismatches)]),
         ?assertEqual([], lists:sublist(Mismatches, 5))
     end || Pool <- ?config(pools, Config)],
    ok.

%% the exact binary form of a numeric text (an array element goes in
%% binary form): each text, read as a parameter, is the text the server
%% reads from the same literal
random_numeric_array_encode(Config) ->
    seed(Config, {34, 35, 36}),
    Texts = [list_to_binary(dream_postgres_driver_numeric_SUITE:random_text()) || _ <- seq()],
    [begin
         Mismatches = lists:append(
                        [begin
                             [{Param}] = rows_on(Pool, "select $1::numeric[]::text", [Batch], #{}),
                             [{Literal}] = rows_on(Pool, ["select array[",
                                                          lists:join(", ", [["'", T, "'::numeric"] || T <- Batch]),
                                                          "]::text"], [], #{}),
                             [{Batch, Param, Literal} || Param =/= Literal]
                         end || Batch <- batches(Texts, 100)]),
         ct:pal("~p: ~p numeric texts encoded, ~p mismatches", [Pool, length(Texts), length(Mismatches)]),
         ?assertEqual([], Mismatches)
     end || Pool <- ?config(pools, Config)],
    ok.

%% the 0x, 0o and 0b forms inside a range and an array: each text, read as
%% a bound or an element, is the text the server reads from the same
%% literal
random_non_decimal_encode(Config) ->
    seed(Config, {37, 38, 39}),
    Texts = [non_decimal_text() || _ <- seq()],
    [begin
         Mismatches = lists:append(
                        [begin
                             [{Param}] = rows_on(Pool, "select $1::numeric[]::text", [Batch], #{}),
                             [{Literal}] = rows_on(Pool, ["select array[",
                                                          lists:join(", ", [["'", T, "'::numeric"] || T <- Batch]),
                                                          "]::text"], [], #{}),
                             [{Range}] = rows_on(Pool, "select $1::numrange::text",
                                                 [{{hd(Batch), unbound}, {true, false}}], #{}),
                             [{RangeLiteral}] = rows_on(Pool, ["select numrange('", hd(Batch),
                                                               "'::numeric, null)::text"], [], #{}),
                             [{Batch, Param, Literal} || Param =/= Literal]
                                 ++ [{hd(Batch), Range, RangeLiteral} || Range =/= RangeLiteral]
                         end || Batch <- batches(Texts, 10)]),
         ct:pal("~p: ~p non-decimal texts encoded, ~p mismatches", [Pool, length(Texts), length(Mismatches)]),
         ?assertEqual([], Mismatches)
     end || Pool <- ?config(pools, Config)],
    ok.

non_decimal_text() ->
    {Prefix, Digits} = lists:nth(rand:uniform(3), [{"0x", "0123456789abcdefABCDEF"},
                                                    {"0o", "01234567"},
                                                    {"0b", "01"}]),
    Size = case rand:uniform(10) of
               10 -> rand:uniform(400);
               _ -> rand:uniform(20)
           end,
    Body = lists:append([[lists:nth(rand:uniform(length(Digits)), Digits)]
                         ++ case rand:uniform(6) of 1 -> "_"; _ -> "" end
                         || _ <- lists:seq(1, Size)]),
    %% no underscore at the end
    Clean = string:trim(Body, trailing, "_"),
    Start = case rand:uniform(6) of 1 -> "_"; _ -> "" end,
    Case = case rand:uniform(4) of 1 -> string:uppercase(Prefix); _ -> Prefix end,
    list_to_binary([lists:nth(rand:uniform(3), ["", "-", "+"]), Case, Start, Clean]).

%% hstore with NULL values and random texts, in the schema ext. The
%% search_path of the pools does not hold ext.
random_hstore(Config) ->
    seed(Config, {40, 41, 42}),
    Values = [#{<<"a">> => null, <<>> => <<>>, <<"b">> => <<"NULL">>}, #{}]
             ++ [hstore_value() || _ <- lists:seq(1, ?RANDOM_VALUES - 2)],
    Pools = [Pool || Pool <- ?config(pools, Config), Pool =/= dream_postgres_driver_default],
    [?assertEqual([{<<"ext.hstore_send">>, <<"\"$user\", public">>}],
                  rows_on(Pool, "select typsend::text, current_setting('search_path') "
                                "from pg_type where typname = 'hstore'", [], #{}))
     || Pool <- Pools],
    round_trips([{pools, Pools}], "ext.hstore", [quote(hstore_literal(V)) || V <- Values], Values).

hstore_value() ->
    maps:from_list([{hstore_text(), case rand:uniform(5) of
                                        1 -> null;
                                        _ -> hstore_text()
                                    end} || _ <- lists:seq(1, rand:uniform(10) - 1)]).

hstore_text() ->
    Chars = [$a, $b, $Z, $0, $\s, $", $\\, $=, $>, $,, $', 16#e9, 16#4e2d, 16#1f600],
    unicode:characters_to_binary([lists:nth(rand:uniform(length(Chars)), Chars)
                                  || _ <- lists:seq(1, rand:uniform(12) - 1)]).

hstore_literal(Map) ->
    lists:join(", ", [[hstore_quote(K), "=>", case V of
                                                  null -> "NULL";
                                                  _ -> hstore_quote(V)
                                              end] || {K, V} <- maps:to_list(Map)]).

hstore_quote(Text) ->
    Escaped = binary:replace(binary:replace(Text, <<"\\">>, <<"\\\\">>, [global]),
                             <<"\"">>, <<"\\\"">>, [global]),
    ["\"", Escaped, "\""].

%% a domain over a composite with a nested composite, NULL fields and a
%% CHECK, a domain over that domain, and an array of the domain
random_domain_over_composite(Config) ->
    seed(Config, {43, 44, 45}),
    Expressions = [["row(", case rand:uniform(5) of
                                1 -> "null";
                                _ -> ["row(", random_text_or_null(), ", ", random_numeric_or_null(), ")"]
                            end, ", ", quote(short_label()), ", ",
                    case rand:uniform(4) of 1 -> "null"; _ -> integer_to_list(rand:uniform(99999)) end,
                    ", array[", random_text_or_null(), ", ", random_text_or_null(), "]::text[])::support_address"]
                   || _ <- seq()],
    round_trips(Config, "support_home", Expressions, none, ?TEXT),
    round_trips(Config, "support_home_again", lists:sublist(Expressions, 250), none, ?TEXT),
    Arrays = [["array[", lists:join(", ", [["(", E, ")::support_home"], "null"]), "]"]
              || E <- lists:sublist(Expressions, 250)],
    round_trips(Config, "support_home[]", Arrays, none, ?TEXT),
    %% the CHECK of the domain runs on a parameter
    [?assertMatch({error, {pgsql_error, #{code := <<"23514">>}}},
                  query(Pool, "select $1::support_home", [{null, null, 1, null}], #{}))
     || Pool <- ?config(pools, Config)],
    ok.

domains_over_enum_and_range(Config) ->
    round_trips(Config, "support_feeling_dd", ["'calm'", "'glad'"], [<<"calm">>, <<"glad">>]),
    round_trips(Config, "support_feeling_dd[]", ["array['calm', null]::support_feeling_dd[]"],
                [[<<"calm">>, null]]),
    round_trips(Config, "support_price_range_again",
                ["numrange(1.50, 2.000)", "'empty'", "numrange(null, 3)"],
                [{{<<"1.50">>, <<"2.000">>}, {true, false}}, empty, {{unbound, <<"3">>}, {false, false}}],
                ?TEXT).

%% the round trip

round_trips(Config, Type, Expressions, Expected) ->
    round_trips(Config, Type, Expressions, Expected, #{}).

%% for each pool: the server reads each expression as Type and the driver
%% decodes it (the decoded term must be the expected term, when there is
%% one), then each decoded term goes back as a parameter, and the text of
%% the server for the parameter must be its text for the expression
round_trips(Config, Type, Expressions, Expected, Options) ->
    [round_trip(Pool, Type, Expressions, Expected, Options) || Pool <- ?config(pools, Config)],
    ok.

round_trip(Pool, Type, Expressions, Expected, Options) ->
    Decoded = lists:append(
                [rows_on(Pool, ["select v, v::text from (values ",
                                lists:join(", ", [["((", E, ")::", Type, ")"] || E <- Batch]),
                                ") t(v)"], [], Options)
                 || Batch <- batches(Expressions, 100)]),
    DecodeMismatches = case Expected of
                           none -> [];
                           _ -> [{E, D} || {E, {D, _}} <- lists:zip(Expected, Decoded), E =/= D]
                       end,
    EncodeMismatches = lists:append(
                         [begin
                              Params = [D || {D, _} <- Batch],
                              Select = lists:join(", ", [["$", integer_to_list(N), "::", Type, "::text"]
                                                         || N <- lists:seq(1, length(Batch))]),
                              [Texts] = rows_on(Pool, ["select ", Select], Params, #{}),
                              [{D, T, S} || {{D, T}, S} <- lists:zip(Batch, tuple_to_list(Texts)), T =/= S]
                          end || Batch <- batches(Decoded, 100)]),
    ct:pal("~p ~s: ~p values, ~p decode mismatches, ~p encode mismatches",
           [Pool, Type, length(Decoded), length(DecodeMismatches), length(EncodeMismatches)]),
    ?assertEqual({[], []}, {lists:sublist(DecodeMismatches, 5), lists:sublist(EncodeMismatches, 5)}),
    ?assertEqual(length(Expressions), length(Decoded)).

%% a batch holds at most Size values and about 2 MB of SQL
batches([], _Size) ->
    [];
batches(List, Size) ->
    {Batch, Rest} = take(List, Size, 2000000, []),
    [Batch | batches(Rest, Size)].

take([], _, _, Acc) ->
    {lists:reverse(Acc), []};
take(List, 0, _, Acc) ->
    {lists:reverse(Acc), List};
take([H | T], N, Bytes, Acc) ->
    Size = erlang:external_size(H),
    case Acc =/= [] andalso Size > Bytes of
        true -> {lists:reverse(Acc), [H | T]};
        false -> take(T, N - 1, Bytes - Size, [H | Acc])
    end.

seed(_Config, Seed) ->
    ct:pal("seed ~p", [Seed]),
    rand:seed(exsss, Seed).

seq() ->
    lists:seq(1, ?RANDOM_VALUES).

%% random pgvector values

%% 1 dimension, a few, 768 and 16000 (the most that pgvector stores)
random_dimensions() ->
    case rand:uniform(100) of
        N when N =< 20 -> 1;
        N when N =< 75 -> rand:uniform(64);
        N when N =< 97 -> 768;
        _ -> 16000
    end.

random_float_list(Dimensions, Random) ->
    [Random() || _ <- lists:seq(1, Dimensions)].

%% a float that a float4 holds exactly: a 24-bit mantissa times a power of 2
random_float4() ->
    case rand:uniform(20) of
        1 -> 0.0;
        _ -> sign_float((rand:uniform(1 bsl 24) - 1) * math:pow(2, rand:uniform(100) - 70))
    end.

%% a float that a float2 holds exactly and that is not too large
random_float2() ->
    case rand:uniform(20) of
        1 -> 0.0;
        _ -> sign_float((1023 + rand:uniform(1024)) * math:pow(2, rand:uniform(30) - 25))
    end.

sign_float(F) ->
    case rand:uniform(2) of
        1 -> F;
        2 -> -F
    end.

vector_literal(Values) ->
    ["'[", lists:join(",", [float_to_list(F, [short]) || F <- Values]), "]'"].

sparsevec_value() ->
    Dimensions = case rand:uniform(4) of
                     1 -> rand:uniform(10);
                     2 -> rand:uniform(1000);
                     _ -> rand:uniform(1000000)
                 end,
    Count = min(Dimensions, case rand:uniform(20) of
                                1 -> 0;
                                2 -> rand:uniform(1000);
                                _ -> rand:uniform(64)
                            end),
    Indices = lists:usort([rand:uniform(Dimensions) || _ <- lists:seq(1, Count)]),
    {sparse_vector, Dimensions, [{I, nonzero_float4()} || I <- Indices]}.

nonzero_float4() ->
    case random_float4() of
        Zero when Zero == 0 -> nonzero_float4();
        F -> F
    end.

sparsevec_literal({sparse_vector, Dimensions, Elements}) ->
    ["'{", lists:join(",", [[integer_to_list(I), ":", float_to_list(F, [short])] || {I, F} <- Elements]),
     "}/", integer_to_list(Dimensions), "'"].

%% random ltree values

ltree_value() ->
    iolist_to_binary(lists:join(".", [random_label() || _ <- lists:seq(1, rand:uniform(8) - 1)])).

random_label() ->
    Size = case rand:uniform(50) of
               1 -> rand:uniform(1000);
               _ -> rand:uniform(12)
           end,
    Chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-",
    [lists:nth(rand:uniform(length(Chars)), Chars) || _ <- lists:seq(1, Size)].

short_label() ->
    Chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-",
    [lists:nth(rand:uniform(length(Chars)), Chars) || _ <- lists:seq(1, rand:uniform(8))].

lquery_value() ->
    iolist_to_binary(lists:join(".", [random_lquery_level() || _ <- lists:seq(1, rand:uniform(5))])).

random_lquery_level() ->
    case rand:uniform(4) of
        1 -> ["*", random_quantifier()];
        _ -> [case rand:uniform(4) of 1 -> "!"; _ -> "" end,
              lists:join("|", [[short_label(), random_modifiers()] || _ <- lists:seq(1, rand:uniform(3))]),
              case rand:uniform(4) of 1 -> random_quantifier(); _ -> "" end]
    end.

random_quantifier() ->
    N = rand:uniform(5) - 1,
    M = N + rand:uniform(5) - 1,
    case rand:uniform(5) of
        1 -> "";
        2 -> ["{", integer_to_list(N), "}"];
        3 -> ["{", integer_to_list(N), ",}"];
        4 -> ["{,", integer_to_list(M), "}"];
        5 -> ["{", integer_to_list(N), ",", integer_to_list(M), "}"]
    end.

random_modifiers() ->
    [M || M <- "@*%", rand:uniform(3) =:= 1].

ltxtquery_expression(0) ->
    [short_label(), random_modifiers()];
ltxtquery_expression(Depth) ->
    case rand:uniform(5) of
        1 -> ["!", ltxtquery_expression(Depth - 1)];
        2 -> ["(", ltxtquery_expression(Depth - 1), ")"];
        3 -> [ltxtquery_expression(Depth - 1), " & ", ltxtquery_expression(Depth - 1)];
        4 -> [ltxtquery_expression(Depth - 1), " | ", ltxtquery_expression(Depth - 1)];
        5 -> ltxtquery_expression(0)
    end.

quote(Text) ->
    ["'", binary:replace(unicode:characters_to_binary(Text), <<"'">>, <<"''">>, [global]), "'"].

%% random numeric containers

random_numeric() ->
    ["'", dream_postgres_driver_numeric_SUITE:random_finite_text(), "'::numeric"].

random_numeric_or_null() ->
    case rand:uniform(8) of
        1 -> "null::numeric";
        2 -> "'NaN'::numeric";
        3 -> "'-Infinity'::numeric";
        _ -> random_numeric()
    end.

%% numeric(1000,20) holds NaN but not an infinity
random_typmod_numeric_or_null() ->
    case rand:uniform(8) of
        1 -> "null::numeric";
        2 -> "'NaN'::numeric";
        _ -> random_numeric()
    end.

random_bound() ->
    case rand:uniform(12) of
        1 -> "null::numeric";
        2 -> "'Infinity'::numeric";
        3 -> "'-Infinity'::numeric";
        _ -> random_numeric()
    end.

numrange_expression() ->
    case rand:uniform(15) of
        1 ->
            "'empty'::numrange";
        _ ->
            A = random_bound(),
            B = random_bound(),
            Flags = lists:nth(rand:uniform(4), ["'[]'", "'[)'", "'(]'", "'()'"]),
            ["numrange(least(", A, ", ", B, "), greatest(", A, ", ", B, "), ", Flags, ")"]
    end.

random_text_or_null() ->
    case rand:uniform(5) of
        1 -> "null";
        _ ->
            Chars = "ab ,\"'()\\{}",
            quote([lists:nth(rand:uniform(length(Chars)), Chars) || _ <- lists:seq(1, rand:uniform(10) - 1)])
    end.

%% helpers

rows(Query) ->
    rows(Query, []).

rows(Query, Params) ->
    rows(Query, Params, #{}).

rows(Query, Params, Options) ->
    rows_on(dream_postgres_driver_default, Query, Params, Options).

rows_on(Pool, Query, Params, Options) ->
    case query(Pool, Query, Params, Options) of
        #{rows := Rows} ->
            Rows;
        Other ->
            Text = iolist_to_binary(Query),
            ct:fail({query_failed, binary:part(Text, 0, min(300, byte_size(Text))), Other})
    end.

query(Pool, Query, Params, Options) ->
    dream_postgres_driver:query(Query, Params, Options#{pool => Pool}).

reset_reloads() ->
    erlang:trace_pattern({dream_postgres_driver_type_server, reload, 1}, restart, [call_count]).

reloads() ->
    {call_count, Count} = erlang:trace_info({dream_postgres_driver_type_server, reload, 1}, call_count),
    Count.
