-module(dream_postgres_driver_test_utils).

-export([clear_types/1]).

%% the servers of each supported version
-export([version_pools/1,
         reload_types/1]).

%% round trips of a type through the server
-export([rows/1,
         rows/2,
         oid_of/1,
         literal/2,
         round_trip/3,
         round_trip/4,
         param_text/3]).

-include_lib("stdlib/include/assert.hrl").

clear_types(Pool) ->
    [persistent_term:erase(K) || {K={pg_types, P, _}, _} <- persistent_term:get(), P =:= Pool].

rows(Query) ->
    rows(Query, []).

rows(Query, Params) ->
    case dream_postgres_driver:query(Query, Params) of
        #{rows := Rows} ->
            Rows;
        Other ->
            ct:fail({query_failed, iolist_to_binary(Query), Other})
    end.

oid_of(Type) ->
    [{Oid}] = rows(["select '", Type, "'::regtype::oid"]),
    Oid.

%% select a literal, compare the decoded value with the exact Erlang term
literal(Query, Expected) ->
    ?assertEqual([{Expected}], rows(Query)).

round_trip(Type, Value, Text) ->
    round_trip(Type, Value, Text, Value).

%% insert the Erlang term as a parameter, select it back as text and as
%% the decoded term. Each call uses a new table name: dream_postgres_driver caches the
%% parameter types of a query by its text, so the same insert into a table
%% of another type would reuse the old parameter type.
round_trip(Type, Value, Text, Decoded) ->
    Table = ["types_round_trip_", integer_to_list(erlang:unique_integer([positive]))],
    #{command := create} = dream_postgres_driver:query(["create temporary table ", Table, " (v ", Type, ")"]),
    #{command := insert} = dream_postgres_driver:query(["insert into ", Table, " (v) values ($1)"], [Value]),
    ?assertEqual([{Text}], rows(["select v::text from ", Table])),
    ?assertEqual([{Decoded}], rows(["select v from ", Table])),
    #{command := drop} = dream_postgres_driver:query(["drop table ", Table]).

%% for pseudo types, which cannot be the type of a column
param_text(Type, Value, Text) ->
    ?assertEqual([{Text}], rows(["select ($1::", Type, ")::text"], [Value])).

%% Starts one pool (pool_size 1) for each server in the environment
%% variable DREAM_POSTGRES_DRIVER_PORTS, a comma list of ports such as
%% "5516,5517,5518,5519" (the servers postgres-16 to postgres-19 of
%% docker-compose.yml). The user, the password and the database come from
%% DREAM_POSTGRES_DRIVER_USER, DREAM_POSTGRES_DRIVER_PASSWORD and
%% DREAM_POSTGRES_DRIVER_DATABASE, by default those of docker-compose.yml.
%% Without the ports, the list is the default pool. Each pool name starts
%% with Prefix and ends with the port.
version_pools(Prefix) ->
    case os:getenv("DREAM_POSTGRES_DRIVER_PORTS") of
        false ->
            [dream_postgres_driver_default];
        Ports ->
            [start_version_pool(Prefix, list_to_integer(Port))
             || Port <- string:lexemes(Ports, ",")]
    end.

start_version_pool(Prefix, Port) ->
    Pool = list_to_atom(Prefix ++ "_" ++ integer_to_list(Port)),
    {ok, _} = dream_postgres_driver_sup:start_child(
                Pool, #{pool_size => 1,
                        port => Port,
                        database => os:getenv("DREAM_POSTGRES_DRIVER_DATABASE", "test"),
                        user => os:getenv("DREAM_POSTGRES_DRIVER_USER", "test"),
                        password => os:getenv("DREAM_POSTGRES_DRIVER_PASSWORD", "password")}),
    Pool.

%% loads the types of Pool again, for types that a test made after the
%% pool started
reload_types(Pool) ->
    {ok, Ref, Conn} = dream_postgres_driver:checkout(Pool),
    try
        dream_postgres_driver_connection:reload_types(Conn)
    after
        dream_postgres_driver:checkin(Ref, Conn)
    end.
