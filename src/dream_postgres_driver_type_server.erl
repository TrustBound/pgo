-module(dream_postgres_driver_type_server).

-export([start_link/2,
         clear/1,
         reload/1,
         reload_cast/1]).

-export([init/1,
         callback_mode/0,
         ready/3,
         terminate/3]).

-include("dream_postgres_driver_internal.hrl").
-include_lib("pg_types/include/pg_types.hrl").
-include_lib("kernel/include/logger.hrl").

%% last_reload is the time when the last load that worked started. The
%% load reads pg_type after that time, so it sees every type that was
%% committed before it. A request made before that time is for a type that
%% was committed before the request, so that load has it, and the request
%% needs no new load. A request made after that time can be for a type
%% that was committed after the load read pg_type, so it loads again.
%% Before, last_reload was the time when the load ended, and a request
%% made during a load was skipped, also for a type that the load did not
%% see.
-record(data, {pool        :: atom(),
               pool_config  :: dream_postgres_driver:pool_config(),
               last_reload :: integer() | undefined}).

start_link(Pool, PoolConfig) ->
    gen_statem:start_link(?MODULE, [Pool, PoolConfig], []).

%% Removes the types of Pool from the pg_types table. pg_types keeps the
%% table for the life of its own application, so the types that an earlier
%% pool of the same name loaded stay in it after that pool stops. A query
%% finds a type in the table and does not wait for the load of the new
%% pool, so it could decode with a module or an oid of the old pool. With
%% no types in the table, a query asks the type server to load them and
%% waits for the load. pg_types has no function to remove types.
-spec clear(atom()) -> ok.
clear(Pool) ->
    true = ets:match_delete(?PG_TYPES_TABLE, {{Pool, '_'}, '_'}),
    ok.

reload(Pid) ->
    gen_statem:call(Pid, {reload, erlang:monotonic_time()}).

reload_cast(Pid) ->
    gen_statem:cast(Pid, {reload, erlang:monotonic_time()}).

init([Pool, PoolConfig]) ->
    {ok, ready, #data{pool=Pool, pool_config=PoolConfig},
     {next_event, internal, load}}.

callback_mode() ->
    state_functions.

ready(internal, load, Data=#data{pool=Pool,
                                 pool_config=PoolConfig}) ->
    Start = erlang:monotonic_time(),
    case load(Pool, -1, 0, PoolConfig) of
        failed ->
            %% not using a timer because this initial load, so want to block
            timer:sleep(500),
            {keep_state_and_data, [{next_event, internal, load}]};
        _ ->
            {keep_state, Data#data{last_reload=Start}}
    end;
ready({call, From}, {reload, RequestTime}, Data) ->
    {keep_state, reload(RequestTime, Data), [{reply, From, ok}]};
ready(cast, {reload, RequestTime}, Data) ->
    {keep_state, reload(RequestTime, Data)};
ready(_, _, _Data) ->
    keep_state_and_data.

terminate(_, _, _Data) ->
    %% TODO: add trap_exit and tell pg_types to erase all pool data?
    ok.

%% loads the types for a request of RequestTime, unless a load that
%% started after the request already worked. A load that failed does not
%% change last_reload, so the next request tries again.
reload(RequestTime, Data=#data{pool=Pool, pool_config=PoolConfig, last_reload=LastReload}) ->
    Start = erlang:monotonic_time(),
    case load(Pool, LastReload, RequestTime, PoolConfig) of
        failed -> Data;
        ok -> Data;
        _TypeInfos -> Data#data{last_reload=Start}
    end.

load(Pool, LastReload, RequestTime, PoolConfig) when LastReload < RequestTime ->
    try dream_postgres_driver_handler:open(Pool, PoolConfig) of
        {ok, Conn=#conn{parameters=Parameters}} ->
            case load_and_update_types(Conn, Pool) of
                failed ->
                    failed;
                TypeInfos ->
                    ok = update(Pool, TypeInfos, Parameters),
                    TypeInfos
            end;
        {error, _} ->
            failed
    catch
        _:_ ->
            failed
    end;
load(_, _, _, _) ->
    ok.

%% Puts the type map of a load into the pg_types table in one step. The
%% map is built first, then all entries go in with one ets:insert/2 of a
%% list, which ETS makes atomic and isolated: a query that reads the table
%% during the insert sees all the new entries or none of them.
%% pg_types:update/3 inserted the entries one at a time, so a query could
%% find a range and not yet its subtype (unknown_oid for date in a
%% daterange) during the first load of a pool.
update(Pool, TypeInfos, Parameters) ->
    Types = pg_types:update_map(TypeInfos, Parameters, #{}),
    true = ets:insert(?PG_TYPES_TABLE, [{{Pool, Oid}, TypeInfo} || {Oid, TypeInfo} <- maps:to_list(Types)]),
    ok.

%% The name of a function of a type (typsend and the others) without its
%% schema. A regproc as text has the schema when the schema is not in the
%% search_path, such as `ext.hstore_send' for an extension in the schema
%% ext. pg_types matches the codec of a type by the bare name of typsend,
%% so the query reads proname from pg_proc by the oid of the function. A
%% type with no such function (0) gets `-', the text of regproc 0.
-define(PROC_NAME(Column),
        ["coalesce((SELECT p.proname FROM pg_proc AS p WHERE p.oid = ", Column, "), '-')"]).

%% TODO: only return oids not already selected in previous runs
%% The base_oid of a range or of a multirange is the oid of the subtype of
%% its ranges. pg_range.rngmultitypid is new in PostgreSQL 14, so the
%% multirange join is only in the query for a server of version 14 or later.
-define(BOOTSTRAP_QUERY(MultirangeJoin),
        ["SELECT t.oid, t.typname, ",
         ?PROC_NAME("t.typsend"), ", ", ?PROC_NAME("t.typreceive"), ", t.typlen, ",
         ?PROC_NAME("t.typoutput"), ", ", ?PROC_NAME("t.typinput"), ", "
         "t.typelem, coalesce(r.rngsubtype, 0), ARRAY ("
         "SELECT a.atttypid FROM pg_attribute AS a "
         "WHERE a.attrelid = t.typrelid AND a.attnum > 0 AND NOT a.attisdropped "
         "ORDER BY a.attnum), t.typbasetype "
         "FROM pg_type AS t LEFT JOIN pg_range AS r ON r.rngtypid = t.oid "
         "OR (t.typbasetype <> 0 AND r.rngtypid = t.typbasetype) ",
         MultirangeJoin,
         "ORDER BY t.oid"]).

-define(MULTIRANGE_JOIN, "OR r.rngmultitypid = t.oid "
                         "OR (t.typbasetype <> 0 AND r.rngmultitypid = t.typbasetype) ").

bootstrap_query(#conn{parameters=Parameters}) ->
    case server_major_version(maps:get(<<"server_version">>, Parameters, <<>>)) of
        Major when is_integer(Major), Major >= 14 ->
            ?BOOTSTRAP_QUERY(?MULTIRANGE_JOIN);
        _ ->
            ?BOOTSTRAP_QUERY("")
    end.

%% server_version is like <<"17.2 (Debian 17.2-1.pgdg120+1)">> or <<"9.6.24">>
server_major_version(Version) ->
    case string:to_integer(Version) of
        {Major, _} when is_integer(Major) ->
            Major;
        _ ->
            unknown
    end.

load_and_update_types(Conn, Pool) ->
    try
        case dream_postgres_driver_handler:simple_query(Conn, bootstrap_query(Conn)) of
            {ok, Oids} ->
                resolve_domains(
                [{binary_to_integer(BaseType), #type_info{oid=binary_to_integer(Oid),
                            pool=Pool,
                            name=binary:copy(Name),
                            typsend=binary:copy(Send),
                            typreceive=binary:copy(Receive),
                            typlen=binary_to_integer(Len),
                            output=binary:copy(Output),
                            input=binary:copy(Input),
                            elem_oid=binary_to_integer(ArrayOid),
                            base_oid=binary_to_integer(BaseOid),
                            comp_oids=parse_array_oids(CompOids)}}
                 || [Oid, Name, Send, Receive, Len, Output, Input, ArrayOid, BaseOid, CompOids, BaseType] <- Oids]);
            {error, {dream_postgres_driver_error, PgoError}} ->
                ?LOG_WARNING("Unable to load type information. query failed with error: ~p", [PgoError]),
                failed
        end
    catch
        Class:Reason:Stacktrace ->
            ?LOG_WARNING("Unable to load type information. dream_postgres_driver will not function properly: ~s", [erl_error:format_exception(Class, Reason, Stacktrace)]),
            failed
    after
        dream_postgres_driver_handler:close(Conn)
    end.

%% A domain has the send function of its base type, but pg_type gives it
%% no fields (typrelid is 0), and a domain over a domain has no range
%% subtype in the query. Each domain gets the codec facts of the type at
%% the end of its chain of base types: the fields of a composite, the
%% element of an array and the subtype of a range or a multirange. So a
%% domain over a composite encodes and decodes with the field types of
%% the composite, also inside an array and through a domain over a domain.
resolve_domains(Types) ->
    ByOid = maps:from_list([{Oid, Type} || Type = {_, #type_info{oid=Oid}} <- Types]),
    [case BaseType of
         0 ->
             TypeInfo;
         _ ->
             #type_info{comp_oids=CompOids, elem_oid=ElemOid, base_oid=RangeBase} =
                 root_type(BaseType, ByOid, TypeInfo),
             TypeInfo#type_info{comp_oids=CompOids, elem_oid=ElemOid, base_oid=RangeBase}
     end || {BaseType, TypeInfo} <- Types].

%% the type at the end of the chain of base types; Default when a base is
%% not in the result
root_type(Oid, ByOid, Default) ->
    case maps:find(Oid, ByOid) of
        {ok, {0, TypeInfo}} -> TypeInfo;
        {ok, {BaseType, _}} -> root_type(BaseType, ByOid, Default);
        error -> Default
    end.

parse_array_oids(null) ->
    [];
parse_array_oids(<<>>) ->
    [];
parse_array_oids(<<"{}">>) ->
    [];
parse_array_oids(<<"{", Rest/binary>>) ->
    parse_array_oids(Rest, []).

parse_array_oids(Bin, Acc) ->
    case string:to_integer(Bin) of
        {Int, <<",", Rest/binary>>} ->
            parse_array_oids(Rest, [Int | Acc]);
        {Int, <<"}">>} ->
            lists:reverse([Int | Acc])
    end.
