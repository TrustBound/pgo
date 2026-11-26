%%%-------------------------------------------------------------------
%% @doc The named prepared statements of one connection.
%%
%% A query prepares its SQL one time on a connection, under a name, and
%% later runs bind the name. The cache keeps, for each SQL text, the name,
%% the parameter types and the column types of the description, and the
%% types that had no codec then. The server checks at the bind that the
%% result types of the statement did not change: after a schema change it
%% refuses the bind with 0A000, before the statement runs.
%%
%% The cache holds at most `statement_cache_size' statements (the pool
%% setting, 512 by default). When it is full, the statement that was used
%% the longest time ago leaves it, and its name is closed on the server at
%% the start of the next query. A forgotten statement is closed the same
%% way. The table belongs to the connection process: a new connection (also
%% after a reconnect) starts with an empty cache. When that process stopped,
%% the table is gone; a query on its connection then works as with no cache
%% (and fails on the closed socket).
%% @end
%%%-------------------------------------------------------------------
-module(dream_postgres_driver_statements).

-export([new/1,
         lookup/2,
         next_name/1,
         insert/6,
         forget/2,
         pending_closes/1,
         closes_sent/2,
         delete/1]).

-export_type([cache/0]).

-type cache() :: ets:tid().

-define(DEFAULT_SIZE, 512).

%% @doc A new, empty cache that holds at most Size statements.
-spec new(pos_integer() | undefined) -> cache().
new(undefined) ->
    new(?DEFAULT_SIZE);
new(Size) when is_integer(Size), Size > 0 ->
    Cache = ets:new(?MODULE, [set, public]),
    true = ets:insert(Cache, [{size, Size}, {counter, 0}, {closes, []}]),
    Cache.

%% @doc The statement of Sql: its name, its parameter types, its column
%% types and its types with no codec. A hit marks it as used now.
-spec lookup(cache(), binary()) -> {binary(), [integer()], [integer()], [integer()]} | not_found.
lookup(Cache, Sql) ->
    gone(fun() ->
                 case ets:lookup(Cache, {statement, Sql}) of
                     [{Key, Name, ParameterTypes, ColumnTypes, NoCodec, _Used}] ->
                         true = ets:update_element(Cache, Key, {6, used()}),
                         {Name, ParameterTypes, ColumnTypes, NoCodec};
                     [] ->
                         not_found
                 end
         end, not_found).

%% @doc A name for a new statement of the connection.
-spec next_name(cache()) -> binary().
next_name(Cache) ->
    gone(fun() ->
                 N = ets:update_counter(Cache, counter, 1),
                 <<"dream_", (integer_to_binary(N))/binary>>
         end, <<>>).

%% @doc Keeps a described statement. When the cache is then over its size,
%% the statement used the longest time ago leaves it, and its name waits
%% for a close.
-spec insert(cache(), binary(), binary(), [integer()], [integer()], [integer()]) -> ok.
insert(Cache, Sql, Name, ParameterTypes, ColumnTypes, NoCodec) ->
    gone(fun() -> insert_(Cache, Sql, Name, ParameterTypes, ColumnTypes, NoCodec) end, ok).

insert_(Cache, Sql, Name, ParameterTypes, ColumnTypes, NoCodec) ->
    true = ets:insert(Cache, {{statement, Sql}, Name, ParameterTypes, ColumnTypes, NoCodec, used()}),
    [{size, Size}] = ets:lookup(Cache, size),
    Statements = ets:match_object(Cache, {{statement, '_'}, '_', '_', '_', '_', '_'}),
    case length(Statements) > Size of
        true ->
            [{{statement, OldSql}, _, _, _, _, _} | _] = lists:keysort(6, Statements),
            forget(Cache, OldSql);
        false ->
            ok
    end.

%% @doc Removes the statement of Sql, and its name waits for a close.
-spec forget(cache(), binary()) -> ok.
forget(Cache, Sql) ->
    gone(fun() -> forget_(Cache, Sql) end, ok).

forget_(Cache, Sql) ->
    case ets:take(Cache, {statement, Sql}) of
        [{_, Name, _, _, _, _}] ->
            [{closes, Closes}] = ets:lookup(Cache, closes),
            true = ets:insert(Cache, {closes, [Name | Closes]}),
            ok;
        [] ->
            ok
    end.

%% @doc The names that wait for a close on the server.
-spec pending_closes(cache()) -> [binary()].
pending_closes(Cache) ->
    gone(fun() ->
                 [{closes, Closes}] = ets:lookup(Cache, closes),
                 Closes
         end, []).

%% @doc The query sent a close for each of Names.
-spec closes_sent(cache(), [binary()]) -> ok.
closes_sent(Cache, Names) ->
    gone(fun() ->
                 [{closes, Closes}] = ets:lookup(Cache, closes),
                 true = ets:insert(Cache, {closes, Closes -- Names}),
                 ok
         end, ok).

%% @doc Deletes the cache of a connection that closed.
-spec delete(cache() | undefined) -> ok.
delete(undefined) ->
    ok;
delete(Cache) ->
    try ets:delete(Cache) of
        true -> ok
    catch
        error:badarg -> ok
    end.

%% Fun, or Default when the table is gone (its connection process stopped)
gone(Fun, Default) ->
    try Fun()
    catch
        error:badarg -> Default
    end.

used() ->
    erlang:unique_integer([monotonic]).
