%%% ---------------------------------------------------------------------------
%%% @author Tristan Sloughter <t@crashfast.com>
%%%
%%% @doc Postgres driver and pool for Erlang.
%%%
%%% This module provides functions for interacting with a pool and
%%  querying the database.
%%%
%%% == Errors ==
%%%
%%% `query/1,2,3', `query/4' and `transaction/1,2,3' return `{error, E}'
%%% with one of these terms. There is no other error term.
%%%
%%% <ul>
%%% <li>`{pgsql_error, Fields}': the server refused the query. `Fields'
%%%   has `code' (the SQLSTATE), `message', `severity' and the other
%%%   fields that the server sent.</li>
%%% <li>`#{error := badarg_encoding, value := V, type_info := T}': a
%%%   parameter does not have the form that the codec of its type takes.</li>
%%% <li>`{encode_failed, TypeName, {Class, Reason}}': the codec of the type
%%%   `TypeName' raised the exception `Class:Reason' for a parameter.</li>
%%% <li>`#{error := badarg_decoding, reason := R, type := T, column := C}':
%%%   the driver cannot decode a value of the result (`decoding_error()').</li>
%%% <li>`#{error := unknown_oid, oid := Oid}': a parameter or a column of a
%%%   type with no codec (`unknown_oid_error()').</li>
%%% <li>`{dream_postgres_driver_protocol, {parameters, Expected, Given}}':
%%%   the number of parameters is wrong.</li>
%%% <li>`{socket_error, Reason}': a send or a receive on the socket of the
%%%   connection failed during the query. `closed': the server ended the
%%%   session (also for `einval' and `enotconn' of the closed socket).
%%%   `econnreset': the peer reset the connection, or a write came after
%%%   the reset. `epipe': a write after the connection closed, when the OS
%%%   gives it (OTP gives `econnreset' or `closed' for it on Linux and
%%%   macOS). Any other reason is the `inet:posix()' reason of the OS. On
%%%   an ssl connection, OTP's ssl gives `closed' also for a reset.</li>
%%% <li>`{protocol_error, Detail}': the server sent something that is not
%%%   the PostgreSQL protocol that the driver expects.</li>
%%% <li>`query_timeout': the query ran past its deadline.</li>
%%% <li>`none_available', `none_available_no_queuing': the pool has a
%%%   connection, but no connection was free in time (or, with
%%%   `{queue, false}', at once).</li>
%%% <li>`{connect_failed, Reason}': the pool has no connection, because the
%%%   last connect failed. `Reason' is the error of `connect_error()'.</li>
%%% </ul>
%%%
%%% A connect error (`connect_error()') is one of:
%%% `{dream_postgres_driver_error, Fields}' (the server refused the login,
%%% for example `28P01' for a wrong password, `3D000' for a missing
%%% database, `28000' for a role that pg_hba refuses),
%%% `{dns_failed, Host}' (the lookup of the host name failed: OTP gives
%%% `nxdomain' for every failed lookup, a timeout of the resolver
%%% included), `{socket_error, Reason}' (an error of the OS, for example
%%% `econnrefused' or `etimedout', or `closed' when the server closed the
%%% connection before the login completed), `{tls_error, Reason}'
%%% (`ssl_refused' when the server has no SSL, or the error of
%%% `ssl:connect/2'), `{protocol_error, Detail}' and `{null_byte, password}'
%%% (from a password function only).
%%%
%%% The pool refuses a configuration that cannot connect when it starts,
%%% with a `config_error()': `{null_byte, password}' or
%%% `{null_byte, {parameter, Name}}' (PostgreSQL cannot receive a null byte
%%% in the startup packet), `{invalid_host, Host}' (a character that is not
%%% visible ASCII) or `{invalid_port, Port}' (not 0 to 65535).
%%%
%%% == Types with no codec ==
%%%
%%% A result column of a type with no codec (such as `aclitem', or an
%%% extension type that no codec knows) comes in text format: its value is a
%%% binary with the text of the server, as `value::text' gives it. The
%%% driver picks the format of each column from its type at the bind, and
%%% the other columns stay binary. An array, a composite or a range with an
%%% element, a field or a subtype of such a type is text too. A binary for a
%%% parameter of such a type goes in text format, and the server reads it
%%% with the input function of the type.
%%%
%%% Exceptions are not errors of the query: a call of a pool that does not
%%% run, a query on another pool in a transaction, a rolled-back
%%% transaction, a decode that a codec cannot do, and a timeout of the
%%% type server raise.
%%% @end
%%% ---------------------------------------------------------------------------
-module(dream_postgres_driver).

-export([start_pool/2,
         query/1,
         query/2,
         query/3,
         query/4,
         transaction/1,
         transaction/2,
         transaction/3,
         with_conn/2,
         checkout/1,
         checkout/2,
         checkin/2,
         break/1,
         conn_extra/1,
         format_error/1]).

-include("dream_postgres_driver_internal.hrl").
-include_lib("opentelemetry_api/include/otel_tracer.hrl").

-export_type([result/0,
              error/0,
              decoding_error/0,
              connect_error/0,
              config_error/0,
              unknown_oid_error/0,
              pool/0,
              row/0,
              options/0,
              pool_config/0,
              decode_fun/0,
              decode_option/0]).

-type result() :: #{command := atom(),
                    num_rows := non_neg_integer() | table,
                    rows := [row()]} | {error, error()}.

-type error() :: {pgsql_error, #{error_field() => binary()}}
                 | pg_types:encoding_error()
                 | {encode_failed, binary(), {error | exit | throw, term()}}
                 | decoding_error()
                 | unknown_oid_error()
                 | {dream_postgres_driver_protocol, {parameters, non_neg_integer(), non_neg_integer()}}
                 | {socket_error, term()}
                 | {protocol_error, term()}
                 | query_timeout
                 | none_available
                 | none_available_no_queuing
                 | {connect_failed, connect_error()}.

%% The error of a connect: see the module doc.
-type connect_error() :: {dream_postgres_driver_error, #{error_field() => binary()}}
                       | {socket_error, term()}
                       | {tls_error, term()}
                       | {protocol_error, term()}
                       | {dns_failed, binary()}
                       | {null_byte, password}.

%% The error of a pool start for a configuration that cannot connect: see
%% the module doc.
-type config_error() :: {null_byte, password | {parameter, binary()}}
                      | {invalid_host, binary()}
                      | {invalid_port, term()}.

%% A value of the result that the driver cannot decode, such as a NaN
%% coordinate of a geometric type (reason non_finite_coordinate). Type is
%% the name of the type, and column is the name of the result column (an
%% atom with the decode option column_name_as_atom).
-type decoding_error() :: #{error := badarg_decoding,
                            module := module(),
                            column := binary() | atom(),
                            reason := atom(),
                            type := binary(),
                            value := binary()}.

%% A parameter or a column of a type with no codec, also after the driver
%% loaded the types of the pool again one time.
%% The driver loads the types again on its own connection, so it cannot
%% see a type that an open transaction made: that type gives this error
%% until the transaction commits.
-type unknown_oid_error() :: #{error := unknown_oid,
                               module := module(),
                               oid := pg_types:oid(),
                               column => binary() | atom()}.

-type pool() :: atom().

-type row() :: tuple() | map().
-type fields() :: [#row_description_field{}].
-type decode_fun() :: fun((row(), fields()) -> row()) | undefined.

-type decode_option() :: return_rows_as_maps | {return_rows_as_maps, boolean()} |
                         column_name_as_atom | {column_name_as_atom, boolean()} |
                         numeric_as_text | {numeric_as_text, boolean()} |
                         {decode_fun, decode_fun()}.

-type pool_option() :: queue | {queue, boolean()} |
                       {timeout, timeout()} | {deadline, integer()}.
-type options() :: #{pool => atom(),
                     trace => boolean(),
                     include_statement_span_attribute => boolean(),
                     queue => boolean(),
                     decode_opts => [decode_option()],
                     pool_options => [pool_option()]}.

-type pool_config() :: #{host => string(),
                         port => integer(),
                         user => string(),
                         password => string() | fun(() -> iodata()),
                         database => string(),
                         application_name => atom() | iodata(),

                         %% pool specific settings
                         pool_size => integer(),
                         queue_target => integer(),
                         queue_interval => integer(),
                         idle_interval => integer(),

                         %% gen_tcp socket options
                         socket_options => [gen_tcp:connect_option()],

                         %% named prepared statements (true by default), and
                         %% the most that each connection keeps (512)
                         prepared_statements => boolean(),
                         statement_cache_size => pos_integer(),

                         %% defaults for options used at query time
                         queue => boolean(),
                         trace => boolean(),
                         decode_opts => [decode_option()],

                         %% any value, kept with the pool and given back by conn_extra/1
                         extra => term()} |
                       list({atom(), string() | integer() | boolean()}).

%% @doc Starts connection pool as a child of dream_postgres_driver_sup. A
%% configuration that cannot connect gives a `config_error()'.
-spec start_pool(pool(), pool_config()) -> {ok, pid()} | {error, config_error() | term()}.
start_pool(Name, PoolConfig) ->
    dream_postgres_driver_sup:start_child(Name, PoolConfig).

%% @equiv query(Query, [], #{})
-spec query(iodata()) -> result().
query(Query) ->
    query(Query, [], #{}).

%% @equiv query(Query, Params, #{})
-spec query(iodata(), list()) -> result().
query(Query, Params) ->
    query(Query, Params, #{}).

%% @doc Executes an extended query either on a Pool or a provided connection.
-spec query(iodata(), list(), options()) -> result().
query(Query, Params, Options) ->
    case get(dream_postgres_driver_transaction_connection) of
        undefined ->
            Pool = maps:get(pool, Options, dream_postgres_driver_default),
            PoolOptions = maps:get(pool_options, Options, []),
            case checkout(Pool, PoolOptions) of
                {ok, Ref={_, _, _, Holder}, Conn} ->
                    try
                        query(Query, Params, Options, Conn)
                    of
                        {error, {socket_error, closed}} ->
                            maybe_timeout_error(Holder);
                        Result ->
                            Result
                    after
                        checkin(Ref, Conn)
                    end;
                {error, _}=E ->
                    E
            end;
        Conn=#conn{pool=Pool} ->
            %% verify we aren't trying to run a query against another pool from a transaction
            case maps:get(pool, Options, Pool) of
                P when P =:= Pool ->
                    query(Query, Params, Options, Conn);
                P ->
                    error({in_other_pool_transaction, P})
            end
    end.

query(Query, Params, Options, Conn=#conn{trace=TraceDefault,
                                         trace_attributes=TraceAttributes,
                                         include_statement_span_attribute=IncludeStatementDefault,
                                         decode_opts=DefaultDecodeOpts}) ->
    DecodeOptions = maps:get(decode_opts, Options, []),
    DoTrace = maps:get(trace, Options, TraceDefault),
    IncludeStatement = maps:get(include_statement_span_attribute,
                                Options,
                                IncludeStatementDefault),

    %% if the SDK (`opentelemetry' application) isn't running then `with_span` is a no-op.
    %% if the SDK is running then `is_recording' is used so the user can disable the span individually.
    ?with_span(<<"dream_postgres_driver:query/3">>, #{is_recording => if DoTrace -> true; true -> false end,
                                    attributes => [{<<"db.statement">>, iolist_to_binary(Query)}
                                                   || IncludeStatement] ++ TraceAttributes},
               fun(_) ->
                       dream_postgres_driver_handler:extended_query(Conn, Query, Params,
                                                  DecodeOptions ++ DefaultDecodeOpts,
                                                  #{queue_time => undefined})
               end).

%% @equiv transaction(dream_postgres_driver_default, Fun, #{})
-spec transaction(fun(() -> any())) -> any() | {error, any()}.
transaction(Fun) ->
    transaction(dream_postgres_driver_default, Fun, #{}).

%% @equiv transaction(dream_postgres_driver_default, Fun, Options)
-spec transaction(fun(() -> any()), options()) -> any() | {error, any()}.
transaction(Fun, Options) when is_function(Fun) ->
    Pool = maps:get(pool, Options, dream_postgres_driver_default),
    transaction(Pool, Fun, Options).

%% @doc Runs a function, passing it a connection, in a SQL transaction.
-spec transaction(pool(), fun(() -> any()), options()) -> any() | {error, any()}.
transaction(Pool, Fun, Options) ->
    case get(dream_postgres_driver_transaction_connection) of
        undefined ->
            new_transaction(Pool, Fun, Options);
        _Conn ->
            %% already in a transaction
            Fun()
    end.

new_transaction(Pool, Fun, Options) ->
    PoolOptions = maps:get(pool_options, Options, []),
    case checkout(Pool, PoolOptions) of
        {ok, Ref, Conn=#conn{trace=TraceDefault,
                             trace_attributes=TraceAttributes}} ->
            DoTrace = maps:get(trace, Options, TraceDefault),
            ?with_span(<<"dream_postgres_driver:transaction/2">>,
                       #{is_recording => if DoTrace -> true; true -> false end,
                         attributes => TraceAttributes},
                       fun(_) ->
                               Outcome =
                                   try
                                       #{command := 'begin'} = dream_postgres_driver_handler:extended_query(Conn, "BEGIN", [],
                                                                                          #{queue_time => undefined}),
                                       put(dream_postgres_driver_transaction_connection, Conn),
                                       Result = Fun(),
                                       case dream_postgres_driver_handler:extended_query(Conn, "COMMIT", [],
                                                                       #{queue_time => undefined}) of
                                           #{command := commit} -> {committed, Result};
                                           #{command := rollback} -> rolled_back
                                       end
                                   catch
                                       Type:Reason:Stacktrace ->
                                           dream_postgres_driver_handler:extended_query(Conn, "ROLLBACK", [], #{queue_time => undefined}),
                                           erlang:raise(Type, Reason, Stacktrace)
                                   after
                                       checkin(Ref, Conn),
                                       erase(dream_postgres_driver_transaction_connection)
                                   end,
                               case Outcome of
                                   {committed, R} -> R;
                                   rolled_back -> erlang:error(transaction_rolled_back)
                               end
                       end);
        {error, _}=E ->
            E
    end.

with_conn(Conn, Fun) ->
    case get(dream_postgres_driver_transaction_connection) of
        undefined ->
            put(dream_postgres_driver_transaction_connection, Conn),
            try Fun()
            after
                erase(dream_postgres_driver_transaction_connection)
            end;
        OldConn ->
            try Fun()
            after
                put(dream_postgres_driver_transaction_connection, OldConn)
            end
    end.

%% @doc Returns a connection from the pool.
-spec checkout(atom()) -> {ok, dream_postgres_driver_pool:ref(), dream_postgres_driver_pool:conn()} | {error, any()}.
checkout(Pool) ->
    dream_postgres_driver_pool:checkout(Pool, []).

-spec checkout(atom(), [pool_option()]) -> {ok, dream_postgres_driver_pool:ref(), dream_postgres_driver_pool:conn()} | {error, any()}.
checkout(Pool, Options) ->
    dream_postgres_driver_pool:checkout(Pool, Options).

%% @doc Return a checked out connection to its pool
-spec checkin(dream_postgres_driver_pool:ref(), dream_postgres_driver_pool:conn()) -> ok.
checkin(Ref, Conn) ->
    %% a connection whose socket closed goes out of the pool, and its
    %% process connects again
    case dream_postgres_driver_handler:socket_closed(Conn) of
        true -> dream_postgres_driver_pool:disconnect(Ref, closed, Conn, []);
        false -> dream_postgres_driver_pool:checkin(Ref, Conn, [])
    end.

%% @doc Returns the `extra' value of the pool that the connection is from,
%% or `undefined' if the pool config has no `extra'.
-spec conn_extra(dream_postgres_driver_pool:conn()) -> term().
conn_extra(#conn{extra=Extra}) ->
    Extra.

%% @doc Disconnects the socket held by this reference.
-spec break(dream_postgres_driver_pool:conn()) -> ok.
break(Conn) ->
    dream_postgres_driver_connection:break(Conn).

maybe_timeout_error(Holder) ->
    case ets:info(Holder, size) of
        undefined -> {error, query_timeout};
        _ -> {error, {socket_error, closed}}
    end.

format_error(Error=#{module := Module}) ->
    Module:format_error(Error);
format_error(Error) ->
    io_lib:format("Unknown error: ~p", [Error]).

