%% Mostly from the pgsql_connection module in https://github.com/semiocast/pgsql
-module(dream_postgres_driver_handler).

-export([socket_closed/1,
         open/2,
         extended_query/3,
         extended_query/4,
         extended_query/5,
         ping/1,
         setopts/3,
         simple_query/2,
         close/1,
         process_active_data/3,
         check_startup_options/1,
         check_address/1]).

-ifdef(TEST).
-export([startup_parameters/1]).
-endif.

-include("dream_postgres_driver_internal.hrl").
-include_lib("pg_types/include/pg_types.hrl").

-define(DEFAULT_HOST, "127.0.0.1").
-define(DEFAULT_PORT, 5432).
-define(DEFAULT_USER, "postgres").
-define(DEFAULT_PASSWORD, "").

resolve_password(Options) ->
    case maps:get(password, Options, ?DEFAULT_PASSWORD) of
        Fun when is_function(Fun, 0) -> Fun();
        Password -> Password
    end.

% driver options.
%% -type open_option() ::
%%         {host, inet:ip_address() | inet:hostname()} % default: ?DEFAULT_HOST
%%     |   {port, integer()}                       % default: ?DEFAULT_PORT
%%     |   {database, iodata()}                    % default: user
%%     |   {user, iodata()}                        % default: ?DEFAULT_USER
%%     |   {password, iodata()}                    % default: none

%%     |   {ssl, boolean()}                        % default: false
%%     |   {ssl_options, [ssl:ssl_option()]}       % default: []

%%     |   {application_name, atom() | iodata()}   % default: node()
%%     |   {timezone, iodata() | undefined}.        % default: undefined (not set)
%% |   {fetch_oid_map, boolean()}              % default: true
%% |   {reconnect, boolean()}                  % default: true
%% |   {async, pid()}                          % subscribe to notifications (default: no)
%% |   proplists:property().                   % undocumented !

-define(MESSAGE_HEADER_SIZE, 5).

% pgsql extended query states.
%% -type extended_query_mode() :: all | batch | {cursor, non_neg_integer()}.
-type extended_query_loop_state() ::
        % expect parse_complete, then the description of the statement
        {parse_complete_with_params, iodata(), [any()]}
        % expect parameter_description
    |   {parameter_description_with_params, iodata(), [any()]}
        % expect row_description or no_data, then send the bind
    |   {row_description_with_params, iodata(), [any()], [oid()]}
        % expect row_description or no_data, then send the bind
    |   bind_complete
        % expect row_description or no_data
    |   row_description
        % expect data_row or command_complete
    |   {rows, [#row_description_field{}]}
        % expect command_complete
    |   no_data
        % expect ready_for_query
    |   {result, any()}.

-spec extended_query(#conn{}, iodata(), list()) -> dream_postgres_driver:result().
extended_query(Socket, Query, Parameters) ->
    extended_query(Socket, Query, Parameters, [], #{queue_time => undefined}).

-spec extended_query(#conn{}, iodata(), list(), map()) -> dream_postgres_driver:result().
extended_query(Socket, Query, Parameters, Timings) when is_map(Timings) ->
    extended_query(Socket, Query, Parameters, [], Timings).

-spec extended_query(#conn{}, iodata(), list(), dream_postgres_driver:decode_opts(), map()) -> dream_postgres_driver:result().
extended_query(Socket, Query, Parameters, DecodeOptions, _Timings) ->
    DecodeFun = proplists:get_value(decode_fun, DecodeOptions, undefined),
    extended_query(Socket, Query, Parameters, DecodeOptions, DecodeFun, []).

-spec ping(#conn{}) -> ok | {error, term()}.
ping(Conn=#conn{socket=Socket,
                socket_module=SocketModule}) ->
    _ = setopts(SocketModule, Socket, [{active, false}]),
    send(SocketModule, Socket, dream_postgres_driver_protocol:encode_sync_message()),
    flush_until_ready_for_query(ok, Conn).

close(undefined) ->
    ok;
close(Conn=#conn{socket=Socket,
                 socket_module=ssl}) ->
    ok = dream_postgres_driver_statements:delete(Conn#conn.statements),
    ssl:shutdown(Socket, read_write);
close(Conn=#conn{socket=Socket}) ->
    ok = dream_postgres_driver_statements:delete(Conn#conn.statements),
    unlink(Socket),
    exit(Socket, shutdown).

%%--------------------------------------------------------------------
%% @doc Actually open (or re-open) the connection.
%%
-spec open(atom(), dream_postgres_driver:pool_config()) -> {ok, dream_postgres_driver_pool:conn()} | {error, any()}.
open(Pool, PoolConfig) ->
    Host = maps:get(host, PoolConfig, ?DEFAULT_HOST),
    Port = maps:get(port, PoolConfig, ?DEFAULT_PORT),
    ConnectHost = get_connect_address(Host, Port),
    ConnectPort = case ConnectHost of
                      {local, _} -> 0;
                      _ -> Port
                  end,
    SockOpts = maps:get(socket_options, PoolConfig, []),
    TraceDefault = maps:get(trace, PoolConfig, true),
    IncludeStatementDefault = maps:get(include_statement_span_attribute, PoolConfig, true),
    QueueDefault = maps:get(queue, PoolConfig, true),
    DefaultDecodeOpts = maps:get(decode_opts, PoolConfig, []),
    Extra = maps:get(extra, PoolConfig, undefined),
    %% show_econnreset: a reset of the connection by the peer is econnreset,
    %% not closed, so a caller can tell a reset from an ended session
    case gen_tcp:connect(ConnectHost, ConnectPort,
                         SockOpts ++ [binary, {packet, raw}, {active, false}, {show_econnreset, true}]) of
        {ok, Socket} ->
            Conn = #conn{pool=Pool,
                         owner=self(),
                         socket=Socket,
                         parameters=#{},
                         trace=TraceDefault,
                         trace_attributes=[{<<"db.system">>, <<"postgresql">>},
                                           {<<"db.name">>, iolist_to_binary(maps:get(database, PoolConfig))},
                                           %% {<<"db.connection_string">>, <<"">>},
                                           {<<"db.user">>, iolist_to_binary(maps:get(user, PoolConfig, ?DEFAULT_USER))},
                                           {<<"net.peer.name">>, iolist_to_binary(Host)},
                                           {<<"net.peer.port">>, Port},
                                           {<<"net.peer.transport">>, <<"IP.TCP">>}],
                         include_statement_span_attribute=IncludeStatementDefault,
                         queue=QueueDefault,
                         socket_module=case maps:get(ssl, PoolConfig, undefined) of
                                           true -> ssl;
                                           _ ->    gen_tcp
                                       end,
                         decode_opts=DefaultDecodeOpts,
                         extra=Extra},
            case setup(Conn, PoolConfig) of
                {error, _} = SetupError ->
                    %% The server refused SSL or the startup, or the
                    %% socket failed. The connection process lives on and
                    %% tries again, so it must not keep the socket.
                    _ = gen_tcp:close(Socket),
                    SetupError;
                {ok, Ready} ->
                    %% the statement cache of a connection that works
                    {ok, Ready#conn{statements=statement_cache(PoolConfig)}}
            end;
        {error, nxdomain} ->
            %% Only the resolver gives nxdomain (gen_tcp.erl:605), never
            %% the OS. OTP gives nxdomain for every lookup that fails, a
            %% timeout of the resolver included (inet.erl:3804).
            {error, {dns_failed, host_text(Host)}};
        {error, ConnectReason} ->
            {error, {socket_error, ConnectReason}}
    end.

%%--------------------------------------------------------------------
%% @doc Setup the connection, handling the authentication handshake.
%%
%% A new, empty cache of named prepared statements, or undefined with the
%% pool setting prepared_statements => false (for a pooler in transaction
%% mode, which cannot keep a named statement).
statement_cache(PoolConfig) ->
    case maps:get(prepared_statements, PoolConfig, true) of
        true -> dream_postgres_driver_statements:new(maps:get(statement_cache_size, PoolConfig, undefined));
        false -> undefined
    end.

setup(Conn, Options) ->
    case maps:get(ssl, Options, undefined) of
        false ->
            setup_startup(Conn#conn{socket_module=gen_tcp}, Options);
        undefined ->
            setup_startup(Conn#conn{socket_module=gen_tcp}, Options);
        true ->
            setup_ssl(Conn#conn{socket_module=ssl}, Options)
    end.

setup_ssl(Conn=#conn{socket=Socket}, Options) ->
    SSLRequestMessage = dream_postgres_driver_protocol:encode_ssl_request_message(),
    case send(gen_tcp, Socket, SSLRequestMessage) of
        ok ->
            case gen_tcp:recv(Socket, 1) of
                {ok, <<$S>>} ->
                    % upgrade socket.
                    UserSSLOptions = maps:get(ssl_options, Options, []),
                    SSLOptions = default_ssl_options(Options, UserSSLOptions),
                    case ssl:connect(Socket, [binary, {packet, raw}, {active, false} | SSLOptions]) of
                        {ok, SSLSocket} ->
                            case setup_startup(Conn#conn{socket=SSLSocket}, Options) of
                                {error, _} = StartupError ->
                                    _ = ssl:close(SSLSocket),
                                    StartupError;
                                Result ->
                                    Result
                            end;
                        {error, SSLConnectReason} ->
                            gen_tcp:close(Socket),
                            {error, {tls_error, SSLConnectReason}}
                    end;
                {ok, <<$N>>} ->
                    % server is unwilling
                    {error, {tls_error, ssl_refused}};
                {ok, Other} ->
                    %% Not an answer to the SSL request. open/2 closes
                    %% the socket.
                    {error, {protocol_error, {unexpected_ssl_response, Other}}};
                {error, Reason} ->
                    {error, {socket_error, Reason}}
            end;
        {error, _} = SendSSLRequestError ->
            SendSSLRequestError
    end.

%% The secure defaults, without the defaults that an option from the caller
%% replaces. The defaults go first, then the options from the caller.
default_ssl_options(Options, UserSSLOptions) ->
    Host = maps:get(host, Options, ?DEFAULT_HOST),
    SNI = case is_list(Host) of
              true -> Host;
              false -> binary_to_list(iolist_to_binary([Host]))
          end,
    Defaults = [{verify, fun() -> verify_peer end},
                {cacerts, fun public_key:cacerts_get/0},
                {server_name_indication, fun() -> SNI end},
                {customize_hostname_check,
                 fun() -> [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}] end}],
    Replaced = lists:flatmap(fun replaced_defaults/1, proplists:get_keys(UserSSLOptions)),
    [{Key, Value()} || {Key, Value} <- Defaults, not lists:member(Key, Replaced)] ++ UserSSLOptions.

%% The defaults that an option from the caller replaces. The ssl application
%% ignores `cacertfile' when `cacerts' is set, so a CA file from the caller
%% replaces the default CA certificates. The default CA certificates are
%% then not read.
replaced_defaults(cacertfile) -> [cacertfile, cacerts];
replaced_defaults(Key) -> [Key].

%% The parameters of the startup packet: user, database, then the caller's
%% connection_parameters in the caller's order. The application_name pool
%% option, or the node name when that option is not given, is added only
%% when connection_parameters has no application_name. A name that occurs
%% more than once is sent once, with its last value, which is the value
%% PostgreSQL uses. PostgreSQL compares the names of settings without case,
%% so `Application_Name' and `application_name' are the same name.
startup_parameters(Options) ->
    User = maps:get(user, Options, ?DEFAULT_USER),
    Database = maps:get(database, Options, User),
    ConnectionParams = maps:get(connection_parameters, Options, []),
    HasApplicationName = lists:any(fun({Name, _}) ->
                                           parameter_key(Name) =:= {setting, <<"application_name">>}
                                   end, ConnectionParams),
    DefaultParams = case HasApplicationName of
                        true ->
                            [];
                        false ->
                            [{<<"application_name">>, application_name(Options)}]
                    end,
    Params = [{<<"user">>, User}, {<<"database">>, Database} | ConnectionParams ++ DefaultParams],
    {Unique, _} = lists:foldr(fun({Name, _}=Param, {Acc, Seen}) ->
                                      Key = parameter_key(Name),
                                      case maps:is_key(Key, Seen) of
                                          true ->
                                              {Acc, Seen};
                                          false ->
                                              {[Param | Acc], Seen#{Key => true}}
                                      end
                              end, {[], #{}}, Params),
    Unique.

%% The key that PostgreSQL uses for the name of a startup parameter. It
%% compares user, database, options, replication and the `_pq_.' names
%% with case, and the name of a setting without the case of the ASCII
%% letters A to Z.
parameter_key(Name) ->
    case iolist_to_binary(Name) of
        Key = <<"_pq_.", _/binary>> ->
            Key;
        Key when Key =:= <<"user">>; Key =:= <<"database">>;
                 Key =:= <<"options">>; Key =:= <<"replication">> ->
            Key;
        Key ->
            {setting, << <<(if C >= $A, C =< $Z -> C + 32; true -> C end)>>
                         || <<C>> <= Key >>}
    end.

%% A string in the startup packet or in a password message ends at a null
%% byte, so PostgreSQL cannot receive a null byte in the password or in a
%% startup parameter. The pool calls this check when it starts, and
%% setup_startup/2 calls it before it sends anything. A password given as
%% a function is known only at connect time: setup_startup/2 calls the
%% function, then checks the value it returns. The error names the
%% password or the parameter, but never holds a value.
%% gen_tcp:connect/3 exits, and does not return an error, for a host name
%% with a character that is not visible ASCII (inet.erl:3740 gives einval,
%% and gen_tcp.erl:595 makes einval an exit with badarg) and for a port
%% that is not 0 to 65535 (inet_tcp.erl:159 has no clause for it). The
%% pool refuses such a host or port when it starts, so that no connection
%% process exits at each connect. A host that starts with / or @ is the
%% directory of a Unix socket, which no resolver reads.
-spec check_address(map()) -> ok | {error, {invalid_host, binary()} | {invalid_port, term()}}.
check_address(Options) ->
    Host = maps:get(host, Options, ?DEFAULT_HOST),
    Port = maps:get(port, Options, ?DEFAULT_PORT),
    case valid_host(Host) of
        false ->
            {error, {invalid_host, host_text(Host)}};
        true when not is_integer(Port); Port < 0; Port > 65535 ->
            {error, {invalid_port, Port}};
        true ->
            ok
    end.

valid_host("/" ++ _) -> true;
valid_host("@" ++ _) -> true;
valid_host(Host) when is_list(Host) ->
    lists:all(fun(C) -> is_integer(C) andalso C >= 16#21 andalso C =< 16#7e end, Host);
valid_host(Host) when is_atom(Host) ->
    valid_host(atom_to_list(Host));
valid_host(Host) ->
    inet:is_ip_address(Host).

%% The host as text, for an error.
host_text(Host) when is_atom(Host) ->
    atom_to_binary(Host);
host_text(Host) ->
    try unicode:characters_to_binary(Host) of
        Text when is_binary(Text) -> Text;
        _ -> term_text(Host)
    catch
        error:badarg -> term_text(Host)
    end.

term_text(Term) ->
    unicode:characters_to_binary(io_lib:format("~tp", [Term])).

-spec check_startup_options(map()) -> ok | {error, {null_byte, password | {parameter, binary()}}}.
check_startup_options(Options) ->
    case has_null_byte(maps:get(password, Options, ?DEFAULT_PASSWORD)) of
        true ->
            {error, {null_byte, password}};
        false ->
            case [Name || {Name, Value} <- startup_parameters(Options),
                          has_null_byte(Name) orelse has_null_byte(Value)] of
                [] ->
                    ok;
                [Name | _] ->
                    {error, {null_byte, {parameter, iolist_to_binary(Name)}}}
            end
    end.

has_null_byte(0) ->
    true;
has_null_byte(Binary) when is_binary(Binary) ->
    binary:match(Binary, <<0>>) =/= nomatch;
has_null_byte(List) when is_list(List) ->
    lists:any(fun has_null_byte/1, List);
has_null_byte(_) ->
    false.

application_name(Options) ->
    case maps:get(application_name, Options, node()) of
        Name when is_atom(Name) ->
            atom_to_binary(Name, utf8);
        Name ->
            Name
    end.

setup_startup(Conn, Options) ->
    %% Call a password function one time for each connection attempt, so
    %% that the value that is checked is the value that is sent.
    ResolvedOptions = Options#{password => resolve_password(Options)},
    case check_startup_options(ResolvedOptions) of
        ok ->
            send_startup(Conn, ResolvedOptions);
        {error, _} = CheckError ->
            _ = close(Conn),
            CheckError
    end.

send_startup(Conn=#conn{socket_module=SocketModule,
                        socket=Socket,
                        pool=Pool}, Options) ->
    %% Send startup packet connection packet.
    StartupMessage =
        dream_postgres_driver_protocol:encode_startup_message(startup_parameters(Options)),
    case send(SocketModule, Socket, StartupMessage) of
        ok ->
            case receive_message(SocketModule, Socket, Pool, [no_reload_types]) of
                {ok, #error_response{fields = Fields}} ->
                    {error, {dream_postgres_driver_error, Fields}};
                {ok, #authentication_ok{}} ->
                    setup_finish(Conn);
                {ok, #authentication_kerberos_v5{}} ->
                    {error, {protocol_error, {unimplemented, authentication_kerberos_v5}}};
                {ok, #authentication_cleartext_password{}} ->
                    setup_authenticate_cleartext_password(Conn, Options);
                {ok, #authentication_md5_password{salt = Salt}} ->
                    setup_authenticate_md5_password(Conn, Salt, Options);
                {ok, #authentication_sasl_password{methods=MethodsBinary}} ->
                    setup_authenticate_sasl_password(Conn, MethodsBinary, Options);
                {ok, #authentication_scm_credential{}} ->
                    {error, {protocol_error, {unimplemented, authentication_scm}}};
                {ok, #authentication_gss{}} ->
                    {error, {protocol_error, {unimplemented, authentication_gss}}};
                {ok, #authentication_sspi{}} ->
                    {error, {protocol_error, {unimplemented, authentication_sspi}}};
                {ok, #authentication_gss_continue{}} ->
                    {error, {protocol_error, {unimplemented, authentication_sspi}}};
                {ok, Message} ->
                    {error, {protocol_error, {unexpected_message, Message}}};
                {error, _} = ReceiveError -> ReceiveError
            end;
        {error, _} = SendError -> SendError
    end.

setup_authenticate_cleartext_password(Conn, Options) ->
    Password = resolve_password(Options),
    setup_authenticate_password(Conn, Password).

setup_authenticate_sasl_password(Conn, MethodsBinary, Options) ->
    Methods = dream_postgres_driver_protocol:decode_strings(MethodsBinary),
    case lists:member(<<"SCRAM-SHA-256">>, Methods) of
        true ->
            auth_scram(Conn, Options);
        false ->
            {error, {protocol_error, {unimplemented, authentication}}}
    end.

auth_scram(Conn, Options) ->
    Nonce = dream_postgres_driver_scram:get_nonce(16),
    case scram_client_first(Nonce, Conn, Options) of
        {ok, #authentication_server_first_message{first_msg=ServerFirst}} ->
            case scram_client_final(Nonce, ServerFirst, Conn, Options) of
                {{ok, #authentication_server_final_message{final_msg=ServerFinal}}, ServerProof} ->
                    case dream_postgres_driver_scram:parse_server_final(ServerFinal) of
                        {ok, ServerProof} ->
                            setup_finish(Conn);
                        Other ->
                            {error, {protocol_error, {sasl_server_final, Other}}}
                    end;
                {{ok, #error_response{fields = Fields}}, _} ->
                    {error, {dream_postgres_driver_error, Fields}};
                {{ok, UnexpectedMessage}, _} ->
                    {error, {protocol_error, {unexpected_message, UnexpectedMessage}}};
                {{error, _} = Error, _} ->
                    Error;
                {error, _} = Error ->
                    Error
            end;
        {ok, #error_response{fields = Fields}} ->
            {error, {dream_postgres_driver_error, Fields}};
        {ok, UnexpectedMessage} ->
            {error, {protocol_error, {unexpected_message, UnexpectedMessage}}};
        {error, _} = Error ->
            Error
    end.

-spec scram_client_first(dream_postgres_driver_scram:nonce(), #conn{}, maps:map()) -> {ok, term()} | {error, #error_response{}} | {error, term()}.
scram_client_first(Nonce, #conn{socket_module=SocketModule,
                                socket=Socket,
                                pool=Pool}, Options) ->
    User = maps:get(user, Options, ?DEFAULT_USER),
    ClientFirst = dream_postgres_driver_scram:get_client_first(User, Nonce),
    ClientFirstSize = iolist_size(ClientFirst),
    SaslInitialResponse = [<<"SCRAM-SHA-256">>, 0, <<ClientFirstSize:32/integer>>, ClientFirst],
    case send(SocketModule, Socket, dream_postgres_driver_protocol:encode_scram_response_message(SaslInitialResponse)) of
        ok ->
            receive_message(SocketModule, Socket, Pool, []);
        {error, _} = SendError ->
            SendError
    end.

-spec scram_client_final(dream_postgres_driver_scram:nonce(), binary(), #conn{}, maps:map()) -> {{ok, term()}, binary()} | {{error, term()}, binary()} | {error, term()}.
scram_client_final(Nonce, ServerFirst, #conn{socket_module=SocketModule,
                                             socket=Socket,
                                             pool=Pool}, Options) ->
    User = maps:get(user, Options, ?DEFAULT_USER),
    ServerFirstParts = dream_postgres_driver_scram:parse_server_first(ServerFirst, Nonce),
    Password = resolve_password(Options),
    {ClientFinalMessage, ServerProof} = dream_postgres_driver_scram:get_client_final(ServerFirstParts, Nonce, User, Password),
    case send(SocketModule, Socket, dream_postgres_driver_protocol:encode_scram_response_message(ClientFinalMessage)) of
        ok ->
            {receive_message(SocketModule, Socket, Pool, []), ServerProof};
        {error, _} = SendError ->
            SendError
    end.

setup_authenticate_md5_password(Conn, Salt, Options) ->
    User = maps:get(user, Options, ?DEFAULT_USER),
    Password = resolve_password(Options),
    % concat('md5', md5(concat(md5(concat(password, username)), random-salt)))
    <<MD51Int:128>> = crypto:hash(md5, [Password, User]),
    MD51Hex = io_lib:format("~32.16.0b", [MD51Int]),
    <<MD52Int:128>> = crypto:hash(md5, [MD51Hex, Salt]),
    MD52Hex = io_lib:format("~32.16.0b", [MD52Int]),
    MD5ChallengeResponse = ["md5", MD52Hex],
    setup_authenticate_password(Conn, MD5ChallengeResponse).

setup_authenticate_password(Conn=#conn{socket_module=SocketModule,
                                       socket=Socket,
                                       pool=Pool}, Password) ->
    Message = dream_postgres_driver_protocol:encode_password_message(Password),
    case send(SocketModule, Socket, Message) of
        ok ->
            case receive_message(SocketModule, Socket, Pool, []) of
                {ok, #error_response{fields = Fields}} ->
                    {error, {dream_postgres_driver_error, Fields}};
                {ok, #authentication_ok{}} ->
                    setup_finish(Conn);
                {ok, UnexpectedMessage} ->
                    {error, {protocol_error, {unexpected_message, UnexpectedMessage}}};
                {error, _} = ReceiveError -> ReceiveError
            end;
        {error, _} = SendError -> SendError
    end.

setup_finish(Conn=#conn{owner=Pid,
                        socket_module=SocketModule,
                        socket=Socket,
                        pool=Pool,
                        parameters=Parameters}) ->
    case receive_message(SocketModule, Socket, Pool, []) of
        {ok, #parameter_status{name=Name, value=Value}} ->
            gen_statem:cast(Pid, {set_parameter, Name, Value}),
            setup_finish(Conn#conn{parameters=Parameters#{Name => Value}});
        {ok, #backend_key_data{procid = _ProcID, secret = _Secret}} ->
            setup_finish(Conn);
        {ok, #ready_for_query{}} ->
            {ok, Conn};
        {ok, #authentication_ok{}} ->
            setup_finish(Conn);
        {ok, #error_response{fields = Fields}} ->
            {error, {dream_postgres_driver_error, Fields}};
        {ok, Message} ->
            {error, {protocol_error, {unexpected_message, Message}}};
        {error, _} = ReceiveError ->
            ReceiveError
    end.


process_active_data(<<Code:8/integer, Size:32/integer, Tail/binary>>, Conn=#conn{socket=Socket,
                                                                                 socket_module=SocketModule,
                                                                                 parameters=Parameters},
                    NotificationCallback) ->
    TailSize = byte_size(Tail),
    Payload = Size - 4,
    DecodeT = case Payload of
                  0 ->
                      {dream_postgres_driver_protocol:decode_message(Code, <<>>, Conn, []), Tail};
                  _ when Payload =< TailSize ->
                      {PayloadBin, Rest0} = split_binary(Tail, Payload),
                      {dream_postgres_driver_protocol:decode_message(Code, PayloadBin, Conn, []), Rest0};
                  _ when Payload > TailSize ->
                      case SocketModule:recv(Socket, Payload - TailSize) of
                          {ok, Missing} ->
                              {dream_postgres_driver_protocol:decode_message(Code, list_to_binary([Tail, Missing]), Conn, []), <<>>};
                          {error, _} = ErrorRecvPacket ->
                              {ErrorRecvPacket, <<>>}
                      end
              end,
    case DecodeT of
        {{ok, #notification_response{} = Notification}, Rest} ->
            NotificationCallback(Notification),
            process_active_data(Rest, Conn, NotificationCallback);
        {{ok, #notice_response{} = _Notice}, Rest} ->
            process_active_data(Rest, Conn, NotificationCallback);
        {{ok, #parameter_status{name=Name, value=Value}}, Rest} ->
            process_active_data(Rest, Conn#conn{parameters=Parameters#{Name => Value}}, NotificationCallback);
        {{ok, _Message}, Rest} ->
            process_active_data(Rest, Conn, NotificationCallback);
        {{error, _} = _Error, _Rest} ->
            SocketModule:close(Socket),
            Conn#conn{socket = closed}
    end;
process_active_data(<<>>, Conn, _) -> Conn;
process_active_data(PartialHeader, Conn=#conn{socket=Socket,
                                              socket_module=SocketModule}, NotificationCallback) ->
    PartialHeaderSize = byte_size(PartialHeader),
    case SocketModule:recv(Socket, ?MESSAGE_HEADER_SIZE - PartialHeaderSize) of
        {ok, Rest} ->
            process_active_data(list_to_binary([PartialHeader, Rest]), Conn, NotificationCallback);
        {error, _} = _Error ->
            SocketModule:close(Socket),
            Conn#conn{socket=closed}
    end.


-spec extended_query(#conn{}, iodata(), list(), dream_postgres_driver:decode_opts(), any(), list()) -> dream_postgres_driver:result().
extended_query(Conn, Query, Parameters, DecodeOptions, PerRowFun, Acc0) ->
    case extended_query_once(Conn, Query, Parameters, DecodeOptions, PerRowFun, Acc0) of
        {prepare_again, _Error} ->
            %% the server refused the bind of a cached statement (0A000 or
            %% 26000) before it ran, outside a transaction: the cache forgot
            %% it, and this run prepares the statement again
            case extended_query_once(Conn, Query, Parameters, DecodeOptions, PerRowFun, Acc0) of
                {prepare_again, Error} -> Error;
                Result -> Result
            end;
        Result ->
            Result
    end.

%% One run of a query. With named statements (the default), a query that
%% the cache of the connection has binds its name, with the formats of its
%% cached types, in one round trip. Another query is parsed under a new
%% name and described first (Parse, Describe, Flush), then bound; the cache
%% keeps it. With prepared_statements => false, each query is parsed as
%% the unnamed statement and described first, so the formats always come
%% from the current types, at the cost of a round trip.
extended_query_once(Conn=#conn{socket=Socket,
                               socket_module=SocketModule,
                               statements=Statements}, Query, Parameters, DecodeOptions, PerRowFun, Acc0) ->
    _ = setopts(SocketModule, Socket, [{active, false}]),
    Sql = iolist_to_binary(Query),
    Closes = case Statements of
                 undefined -> [];
                 _ -> dream_postgres_driver_statements:pending_closes(Statements)
             end,
    CloseMessages = [dream_postgres_driver_protocol:encode_close_message(statement, Name) || Name <- Closes],
    PacketT = case cached_statement(Statements, Sql) of
                  {Name, ParameterTypes, ColumnTypes, NoCodec} ->
                      TypeInfos = cached_type_infos(Conn, ParameterTypes ++ ColumnTypes, NoCodec),
                      {ParameterInfos, ColumnInfos} = lists:split(length(ParameterTypes), TypeInfos),
                      case encode_bind_describe_execute(Conn, Name, Parameters, ParameterTypes, ParameterInfos,
                                                        bind_formats(ColumnInfos)) of
                          {ok, BindExecute} ->
                              {ok, [CloseMessages, BindExecute], bind_complete,
                               [no_reload_types, {named_statement, Sql} | DecodeOptions]};
                          {_, _} = Error ->
                              Error
                      end;
                  not_found ->
                      Name = case Statements of
                                 undefined -> <<>>;
                                 _ -> dream_postgres_driver_statements:next_name(Statements)
                             end,
                      ParseMessage = dream_postgres_driver_protocol:encode_parse_message(Name, Query, []),
                      DescribeStatementMessage = dream_postgres_driver_protocol:encode_describe_message(statement, Name),
                      FlushMessage = dream_postgres_driver_protocol:encode_flush_message(),
                      LoopState0 = {parse_complete_with_params, Query, Parameters},
                      {ok, [CloseMessages, ParseMessage, DescribeStatementMessage, FlushMessage], LoopState0,
                       [{statement_name, Name, Sql} | DecodeOptions]}
              end,
    Result = case PacketT of
        {ok, SinglePacket, LoopState, LoopDecodeOptions} ->
            case send(SocketModule, Socket, SinglePacket) of
                ok ->
                    closes_sent(Statements, Closes),
                    try
                        receive_loop(LoopState,
                                     PerRowFun,
                                     Acc0,
                                     LoopDecodeOptions,
                                     Conn)
                    catch
                        error:DecodeError=#{error := Tag} when Tag =:= badarg_decoding;
                                                               Tag =:= unknown_oid ->
                            %% a value that the driver cannot decode is an
                            %% error of the query, and the connection stays
                            %% usable
                            flush_until_ready_for_query({error, DecodeError}, Conn);
                        Class:Reason:Stacktrace ->
                            %% flush so we can reuse this connection then reraise exception
                            flush_until_ready_for_query(error, Conn),
                            erlang:raise(Class, Reason, Stacktrace)
                    end;
                {error, _} = SendSinglePacketError ->
                    SendSinglePacketError
            end;
        {_, _} ->
            PacketT
    end,

    _ = setopts(SocketModule, Socket, [{active, once}]),

    Result.

cached_statement(undefined, _Sql) ->
    not_found;
cached_statement(Statements, Sql) ->
    dream_postgres_driver_statements:lookup(Statements, Sql).

closes_sent(undefined, _Closes) ->
    ok;
closes_sent(Statements, Closes) ->
    dream_postgres_driver_statements:closes_sent(Statements, Closes).

setopts(_, closed, _) ->
    ok;
setopts(gen_tcp, Socket, Options) ->
    _ = inet:setopts(Socket, Options);
setopts(ssl, Socket, Options) ->
    _ = ssl:setopts(Socket, Options).

-spec encode_bind_describe_execute(dream_postgres_driver_pool:conn(), iodata(), [any()], [oid()],
                                   [#type_info{} | {unknown_oid, oid()}], all_binary | [text | binary])
                                  -> {ok, iodata()} | {term(), any()}.
encode_bind_describe_execute(Conn, StatementName, Parameters, ParameterDataTypes, TypeInfos, ResultFormats) ->
    DescribeMessage = dream_postgres_driver_protocol:encode_describe_message(portal, ""),
    ExecuteMessage = dream_postgres_driver_protocol:encode_execute_message("", 0),
    SyncOrFlushMessage = dream_postgres_driver_protocol:encode_sync_message(),
    try
        BindMessage = dream_postgres_driver_protocol:encode_bind_message(Conn, "", StatementName, Parameters,
                                                                        ParameterDataTypes, TypeInfos,
                                                                        ResultFormats),
        SinglePacket = [BindMessage, DescribeMessage, ExecuteMessage, SyncOrFlushMessage],
        {ok, SinglePacket}
    catch
        %% encode_bind_message raises only tagged errors: badarg_encoding,
        %% unknown_oid, encode_failed and the parameter count
        error:Exception ->
            {error, Exception}
    end.

%% The result format of each column, from its type: binary for a type with
%% a codec, text for a type with none (such as aclitem, or an extension
%% type that no codec knows). A text column is the text of the server, as
%% value::text gives it. When every column is binary, the bind has one
%% format code for all columns.
%% A type has a codec only when the types inside it have one too: the
%% element of an array, each field of a composite, the subtype of a range or
%% a multirange. An aclitem[] has the codec of arrays, but its elements
%% have none, so it comes as text.
bind_formats(ColumnInfos) ->
    Formats = [case has_codec(Info) of
                   true -> binary;
                   false -> text
               end || Info <- ColumnInfos],
    case lists:member(text, Formats) of
        true -> Formats;
        false -> all_binary
    end.

has_codec({unknown_oid, _}) ->
    false;
has_codec(unknown_oid) ->
    false;
has_codec(#type_info{typsend=Send, pool=Pool, base_oid=BaseOid})
  when Send =:= <<"range_send">>; Send =:= <<"multirange_send">> ->
    has_codec(pg_types:lookup_type_info(Pool, BaseOid));
has_codec(#type_info{elem_oid=ElemOid, elem_type=ElemType}) when ElemOid =/= 0 ->
    has_codec(ElemType);
has_codec(#type_info{comp_types=CompTypes}) when is_list(CompTypes) ->
    lists:all(fun has_codec/1, CompTypes);
has_codec(#type_info{}) ->
    true.

%% The type infos of a cached statement, with no reload for the types that
%% had no codec when the statement was described (NoCodec). Another type
%% with no type info (the types of a pool that started again are not loaded
%% yet) loads the types again, at most one time.
cached_type_infos(Conn, Types, NoCodec) ->
    TypeInfos = dream_postgres_driver_protocol:lookup_type_infos(Conn, Types, false),
    case [Oid || {unknown_oid, Oid} <- TypeInfos, not lists:member(Oid, NoCodec)] of
        [] -> TypeInfos;
        _ -> dream_postgres_driver_protocol:lookup_type_infos(Conn, Types, true)
    end.

%% Sends the bind, the describe of the portal and the execute, after the
%% description of the statement. The types of the parameters and of the
%% columns are looked up together, so the query loads the types again at
%% most one time. The cache then keeps both lists of types.
bind_after_description(Conn=#conn{socket=Socket, socket_module=SocketModule, statements=Statements},
                       Query, Parameters, ParameterTypes, ColumnTypes,
                       DecodeFun, Acc0, DecodeOptions) ->
    {statement_name, Name, Sql} = lists:keyfind(statement_name, 1, DecodeOptions),
    TypeInfos = dream_postgres_driver_protocol:lookup_type_infos(Conn, ParameterTypes ++ ColumnTypes, true),
    {ParameterInfos, ColumnInfos} = lists:split(length(ParameterTypes), TypeInfos),
    _ = Query,
    case Statements of
        undefined ->
            ok;
        _ ->
            NoCodec = [Oid || {unknown_oid, Oid} <- TypeInfos],
            dream_postgres_driver_statements:insert(Statements, Sql, Name, ParameterTypes, ColumnTypes, NoCodec)
    end,
    case encode_bind_describe_execute(Conn, Name, Parameters, ParameterTypes, ParameterInfos,
                                      bind_formats(ColumnInfos)) of
        {ok, SinglePacket} ->
            case send(SocketModule, Socket, SinglePacket) of
                ok ->
                    receive_loop(bind_complete, DecodeFun, Acc0, [no_reload_types | DecodeOptions], Conn);
                {error, _} = SendError ->
                    SendError
            end;
        {_, _} = Error ->
            sync_and_flush(Error, Conn)
    end.

%% After the parse and the describe, the server waits for more messages:
%% a sync ends the query, and the result is Error.
sync_and_flush(Error, Conn=#conn{socket=Socket, socket_module=SocketModule}) ->
    case send(SocketModule, Socket, dream_postgres_driver_protocol:encode_sync_message()) of
        ok -> flush_until_ready_for_query(Error, Conn);
        {error, _} = SendSyncPacketError -> SendSyncPacketError
    end.

-spec receive_loop(extended_query_loop_state(), dream_postgres_driver:decode_fun(), list(), list(), dream_postgres_driver:conn())
                  -> dream_postgres_driver:result() | {prepare_again, {error, term()}}.
receive_loop(LoopState, DecodeFun, Acc0, DecodeOptions, Conn=#conn{socket=Socket,
                                                                   socket_module=SocketModule}) ->
    case receive_message(SocketModule, Socket, Conn, DecodeOptions) of
        {ok, Message} ->
            receive_loop0(Message, LoopState, DecodeFun, Acc0, DecodeOptions, Conn);
        {error, _} = ReceiveError ->
            ReceiveError
    end.

receive_loop0(#parameter_status{name=Name, value=Value}, LoopState, DecodeFun, Acc0, DecodeOptions, Conn=#conn{owner=Pid, parameters=Parameters}) ->
    %% need to send these to the process handling the connection so they aren't lost
    %% as only the result, not the updated connection is returned to the user's call
    %% to `query`
    gen_statem:cast(Pid, {set_parameter, Name, Value}),
    receive_loop(LoopState, DecodeFun, Acc0, DecodeOptions, Conn#conn{parameters=Parameters#{Name => Value}});
%% the answer to the close of a statement that left the cache
receive_loop0(#close_complete{}, LoopState, DecodeFun, Acc0, DecodeOptions, Conn) ->
    receive_loop(LoopState, DecodeFun, Acc0, DecodeOptions, Conn);

%% Path where we ask the backend about what it expects.
%% We ignore row descriptions sent before bind as the format codes are null.
receive_loop0(#parse_complete{}, {parse_complete_with_params, Query, Parameters}, DecodeFun, Acc0, DecodeOptions, Conn) ->
    receive_loop({parameter_description_with_params, Query, Parameters}, DecodeFun, Acc0, DecodeOptions, Conn);
receive_loop0(#parameter_description{data_types=ParameterDataTypes},
              {parameter_description_with_params, Query, Parameters}, DecodeFun,
              Acc0, DecodeOptions, Conn) ->
    %% the bind waits for the row description: the formats of the columns
    %% come from their types
    receive_loop({row_description_with_params, Query, Parameters, ParameterDataTypes},
                 DecodeFun, Acc0, DecodeOptions, Conn);
receive_loop0(Message, {row_description_with_params, Query, Parameters, ParameterDataTypes}, DecodeFun,
              Acc0, DecodeOptions, Conn) when is_record(Message, row_description);
                                              is_record(Message, no_data) ->
    ColumnTypes = case Message of
                      #row_description{fields=Fields} ->
                          [Oid || #row_description_field{data_type_oid=Oid} <- Fields];
                      #no_data{} ->
                          []
                  end,
    bind_after_description(Conn, Query, Parameters, ParameterDataTypes, ColumnTypes,
                           DecodeFun, Acc0, DecodeOptions);

%% Common paths after bind.
receive_loop0(#bind_complete{}, bind_complete, DecodeFun, Acc0, DecodeOptions, Conn) ->
    receive_loop(row_description, DecodeFun, Acc0, DecodeOptions, Conn);
receive_loop0(#no_data{}, row_description, DecodeFun, Acc0, DecodeOptions, Conn) ->
    receive_loop(no_data, DecodeFun, Acc0, DecodeOptions, Conn);
receive_loop0(#row_description{fields = Fields}, row_description, DecodeFun, Acc0, DecodeOptions, Conn) ->
    %% oob_update_oid_map_from_fields_if_required(Conn, Fields, DecodeOptions),
    receive_loop({rows, Fields}, DecodeFun, Acc0, DecodeOptions, Conn);
receive_loop0(#data_row{values = Values}, {rows, Fields} = LoopState, undefined=DecodeFun,
              Acc0, DecodeOptions, Conn=#conn{pool=Pool}) ->
    DecodedRow = dream_postgres_driver_protocol:decode_row(Fields, Values, Pool, DecodeOptions),
    receive_loop(LoopState, DecodeFun, [DecodedRow | Acc0], DecodeOptions, Conn);
receive_loop0(#data_row{values = Values}, {rows, Fields} = LoopState, DecodeFun, Acc0, DecodeOptions, Conn=#conn{pool=Pool}) ->
    DecodedRow = dream_postgres_driver_protocol:decode_row(Fields, Values, Pool, DecodeOptions),
    receive_loop(LoopState, DecodeFun, [DecodeFun(DecodedRow, Fields) | Acc0], DecodeOptions, Conn);
receive_loop0(#command_complete{command_tag = Tag}, _LoopState, DecodeFun, Acc0, DecodeOptions, Conn) ->
    {Command, NumRows} = decode_tag(Tag),
    receive_loop({result, #{command => Command,
                            num_rows => NumRows,
                            rows => lists:reverse(Acc0)}}, DecodeFun, Acc0, DecodeOptions, Conn);
receive_loop0(#ready_for_query{}, {result, Result}, _Fun, _Acc0, _DecodeOptions, __Socket) ->
    Result;
receive_loop0(#error_response{fields = Fields}, LoopState, _Fun, _Acc0, DecodeOptions,
              Conn=#conn{socket=Socket,
                         socket_module=SocketModule}) ->
    Error = {error, {pgsql_error, Fields}},
    % We already sent a Sync except when we sent a Flush :-)
    % - when we asked for the statement description
    % - when MaxRowsStep > 0
    NeedSync = case LoopState of
                   {parse_complete_with_params, _Query, _Args} -> true;
                   {parameter_description_with_params, _Query, _Parameters} -> true;
                   {row_description_with_params, _Query, _Parameters, _Types} -> true;
                   _ -> false
               end,
    Flushed = case NeedSync of
                  true ->
                      case send(SocketModule, Socket, dream_postgres_driver_protocol:encode_sync_message()) of
                          ok -> flush_with_status(Conn);
                          {error, _} = SendSyncPacketError -> SendSyncPacketError
                      end;
                  false ->
                      flush_with_status(Conn)
              end,
    case Flushed of
        {ok, Status} -> stale_statement(Error, maps:get(code, Fields, undefined), Status, DecodeOptions, Conn);
        {error, _} = FlushError -> FlushError
    end;
receive_loop0(#ready_for_query{} = Message, _LoopState, _Fun, _Acc0, _DecodeOptions, _Conn) ->
    {error, {protocol_error, {unexpected_message, Message}}};
receive_loop0(Message, _LoopState, _Fun, _Acc0, _DecodeOptions, Conn=#conn{socket=Socket,
                                                                           socket_module=SocketModule}) ->
    send(SocketModule, Socket, dream_postgres_driver_protocol:encode_sync_message()),
    Error = {error, {protocol_error, {unexpected_message, Message}}},
    flush_until_ready_for_query(Error, Conn).

%% A cached statement whose bind the server refused before it ran: 0A000
%% (cached plan must not change result type, after a schema change) or
%% 26000 (the statement does not exist, after DEALLOCATE or DISCARD). The
%% cache forgets it, and the name is closed with the next query. Outside a
%% transaction (Status idle) the query prepares it again and runs one more
%% time: nothing ran, so that is safe. Inside a transaction the error has
%% aborted the transaction, so the query returns the error: the caller
%% rolls the transaction back and can run it again.
stale_statement(Error, Code, Status, DecodeOptions, #conn{statements=Statements})
  when Code =:= <<"0A000">>; Code =:= <<"26000">> ->
    case lists:keyfind(named_statement, 1, DecodeOptions) of
        {named_statement, Sql} ->
            dream_postgres_driver_statements:forget(Statements, Sql),
            case Status of
                idle -> {prepare_again, Error};
                _ -> Error
            end;
        false ->
            Error
    end;
stale_statement(Error, _Code, _Status, _DecodeOptions, _Conn) ->
    Error.

%% Reads up to the ReadyForQuery after an error, and gives its
%% transaction status.
flush_with_status(Conn=#conn{owner=Pid, socket=Socket, socket_module=SocketModule, parameters=Parameters}) ->
    case receive_message(SocketModule, Socket, Conn, []) of
        {ok, #parameter_status{name=Name, value=Value}} ->
            gen_statem:cast(Pid, {set_parameter, Name, Value}),
            flush_with_status(Conn#conn{parameters=Parameters#{Name => Value}});
        {ok, #ready_for_query{transaction_status=Status}} ->
            {ok, Status};
        {ok, _OtherMessage} ->
            flush_with_status(Conn);
        {error, _} = ReceiveError ->
            ReceiveError
    end.

flush_until_ready_for_query(Result, Conn=#conn{owner=Pid,
                                               socket=Socket,
                                               socket_module=SocketModule,
                                               parameters=Parameters}) ->
    case receive_message(SocketModule, Socket, Conn, []) of
        {ok, #parameter_status{name=Name, value=Value}} ->
            gen_statem:cast(Pid, {set_parameter, Name, Value}),
            flush_until_ready_for_query(Result, Conn#conn{parameters=Parameters#{Name => Value}});
        {ok, #ready_for_query{}} ->
            _ = setopts(SocketModule, Socket, [{active, once}]),
            Result;
        {ok, _OtherMessage} ->
            flush_until_ready_for_query(Result, Conn);
        {error, _} = ReceiveError ->
            ReceiveError
    end.

%%--------------------------------------------------------------------
%% @doc Receive a single packet (in passive mode). Notifications and
%% notices are broadcast to subscribers.
%%
receive_message(SocketModule, Socket, Pool, DecodeOpts) ->
    Result0 = case SocketModule:recv(Socket, ?MESSAGE_HEADER_SIZE) of
                  {ok, <<Code:8/integer, Size:32/integer>>} ->
                      Payload = Size - 4,
                      case Payload of
                          0 ->
                              dream_postgres_driver_protocol:decode_message(Code, <<>>, Pool, DecodeOpts);
                          _ ->
                              case SocketModule:recv(Socket, Payload) of
                                  {ok, Rest} ->
                                      dream_postgres_driver_protocol:decode_message(Code, Rest, Pool, DecodeOpts);
                                  {error, RecvPacketReason} ->
                                      socket_error(SocketModule, Socket, RecvPacketReason)
                              end
                      end;
                  {error, RecvHeaderReason} ->
                      socket_error(SocketModule, Socket, RecvHeaderReason)
              end,
    case Result0 of
        {ok, #notification_response{} = _Notification} ->
            receive_message(SocketModule, Socket, Pool, DecodeOpts);
        {ok, #notice_response{} = _Notice} ->
            receive_message(SocketModule, Socket, Pool, DecodeOpts);
        {ok, _} ->
            Result0;
        {error, {socket_error, _}} ->
            Result0;
        %% decode_message gives an error for a message that it cannot read
        {error, Detail} ->
            {error, {protocol_error, Detail}}
    end.

%% A send of a message. A socket error is {socket_error, Reason}.
send(SocketModule, Socket, Data) ->
    case SocketModule:send(Socket, Data) of
        ok -> ok;
        {error, Reason} -> socket_error(SocketModule, Socket, Reason)
    end.

%% The error of a send or a receive, with the reason of the OS:
%% - closed: the server ended the session. einval and enotconn come from
%%   our own socket after it closed, so they are closed too.
%% - econnreset: the peer reset the connection (the socket has
%%   show_econnreset). OTP also gives econnreset for a write after the
%%   peer reset the connection.
%% - epipe: a write after the connection closed, if the OS gives it. OTP
%%   gives econnreset or closed for it on Linux and macOS.
%% Each of these closes the socket, so the checkin of the connection sees
%% it (socket_closed/1). Another reason, such as timeout, stays as it is.
socket_error(SocketModule, Socket, Reason) when Reason =:= closed; Reason =:= einval;
                                                 Reason =:= enotconn ->
    _ = SocketModule:close(Socket),
    {error, {socket_error, closed}};
socket_error(SocketModule, Socket, Reason) when Reason =:= econnreset; Reason =:= epipe ->
    _ = SocketModule:close(Socket),
    {error, {socket_error, Reason}};
socket_error(_SocketModule, _Socket, Reason) ->
    {error, {socket_error, Reason}}.

%% @doc True when the socket of the connection is closed.
-spec socket_closed(#conn{}) -> boolean().
socket_closed(#conn{socket_module=gen_tcp, socket=Socket}) ->
    erlang:port_info(Socket) =:= undefined;
socket_closed(#conn{socket_module=ssl, socket=Socket}) ->
    case ssl:connection_information(Socket, [protocol]) of
        {ok, _} -> false;
        {error, _} -> true
    end.

%%--------------------------------------------------------------------
%% @doc Decode a command complete tag and result rows and form a result
%% according to the current API.
%%
decode_tag(<<"SELECT ", Num/binary>>) ->
    {select, binary_to_integer(Num)};
decode_tag(<<"INSERT ", Rest/binary>>) ->
    [_Oid, NumRows] = binary:split(Rest, <<" ">>),
    {insert, binary_to_integer(NumRows)};
decode_tag(<<"UPDATE ", Num/binary>>) ->
    {update, binary_to_integer(Num)};
decode_tag(<<"DELETE ", Num/binary>>) ->
    {delete, binary_to_integer(Num)};
decode_tag(<<"FETCH ", Num/binary>>) ->
    {fetch, binary_to_integer(Num)};
decode_tag(<<"MOVE ", Num/binary>>) ->
    {move, binary_to_integer(Num)};
decode_tag(<<"COPY ", Num/binary>>) ->
    {copy, binary_to_integer(Num)};
decode_tag(<<"BEGIN">>) ->
    {'begin', nil};
decode_tag(<<"COMMIT">>) ->
    {commit, nil};
decode_tag(<<"ROLLBACK">>) ->
    {rollback, nil};
decode_tag(Tag) ->
    case binary:split(Tag, <<" ">>) of
        [Verb, Object] ->
            VerbDecoded = decode_verb(Verb),
            ObjectL = decode_object(Object),
            list_to_tuple([VerbDecoded | ObjectL]);
        [Verb] ->
            {decode_verb(Verb), nil}
    end.

decode_verb(Verb) ->
    VerbStr = binary_to_list(Verb),
    VerbLC = string:to_lower(VerbStr),
    list_to_atom(VerbLC).

decode_object(<<FirstByte, _/binary>> = Object) when FirstByte =< $9 andalso FirstByte >= $0 ->
    Words = binary:split(Object, <<" ">>, [global]),
    [list_to_integer(binary_to_list(Word)) || Word <- Words];
decode_object(Object) ->
    ObjectUStr = re:replace(Object, <<" ">>, <<"_">>, [global, {return, list}]),
    ObjectULC = string:to_lower(ObjectUStr),
    [list_to_atom(ObjectULC)].

%% only for the type server

simple_query(Conn=#conn{socket_module=SocketModule,
                        socket=Socket}, Query) ->
    case send(SocketModule, Socket, dream_postgres_driver_protocol:encode_query_message(Query)) of
        ok ->
            simple_query_loop(Conn, []);
        {error, _}=Error ->
            Error
    end.


simple_query_loop(#conn{socket=Socket}=Conn, Acc) ->
    case simple_receive_message(Socket, Conn, []) of
        {ok, row_description} ->
            simple_query_loop(Conn, Acc);
        {ok, #data_row{values = Values}} ->
            simple_query_loop(Conn, [Values | Acc]);
        {ok, command_complete} ->
            simple_query_loop(Conn, Acc);
        {ok, #ready_for_query{}} ->
            {ok, Acc};
        {ok, #error_response{fields=Fields}} ->
            {error, {dream_postgres_driver_error, Fields}};
        {error, _} = ReceiveError ->
            ReceiveError
    end.

simple_receive_message(Socket, _Conn=#conn{socket_module=SocketModule}, _DecodeOpts) ->
    case SocketModule:recv(Socket, ?MESSAGE_HEADER_SIZE) of
        {ok, <<Code:8/integer, Size:32/integer>>} ->
            case SocketModule:recv(Socket, Size - 4) of
                {ok, Rest} ->
                    case Code of
                        $T ->
                            {ok, row_description};
                        $D ->
                            decode_data_row_message(Rest);
                        $C ->
                            {ok, command_complete};
                        $Z ->
                            decode_ready_for_query_message(Rest);
                        $E ->
                            dream_postgres_driver_protocol:decode_error_response_message(Rest)
                    end;
                {error, _} = ErrorRecvPacket ->
                    ErrorRecvPacket
            end;
        {error, _} = ErrorRecvPacketHeader ->
            ErrorRecvPacketHeader
    end.

decode_data_row_message(<<N:16/integer, Rest/binary>> = Payload) ->
    case decode_data_row_values(N, Rest) of
        {ok, Values} ->
            {ok, #data_row{values=Values}};
        {error, _} ->
            {error, {unknow_message, data_row, Payload}}
    end;
decode_data_row_message(Payload) ->
    {error, {unknow_message, data_row, Payload}}.

decode_data_row_values(Columns, Binary) ->
    decode_data_row_values0(Binary, Columns, []).

decode_data_row_values0(<<>>, 0, Acc) -> {ok, lists:reverse(Acc)};
decode_data_row_values0(<<-1:32/signed-integer, Rest/binary>>, N, Acc) when N > 0 ->
    decode_data_row_values0(Rest, N - 1, [null | Acc]);
decode_data_row_values0(<<ValueLen:32/integer, ValueBin:ValueLen/binary, Rest/binary>>, N, Acc) when N > 0 ->
    decode_data_row_values0(Rest, N - 1, [ValueBin | Acc]);
decode_data_row_values0(<<_/binary>>, _N, _Acc) -> {error, invalid_value_len}.

decode_ready_for_query_message(<<$I>>) ->
    {ok, #ready_for_query{transaction_status=idle}};
decode_ready_for_query_message(<<$T>>) ->
    {ok, #ready_for_query{transaction_status=transaction}};
decode_ready_for_query_message(<<$E>>) ->
    {ok, #ready_for_query{transaction_status=error}};
decode_ready_for_query_message(Payload) ->
    {error, {unknown_message, ready_for_query, Payload}}.

get_connect_address(Host, Port) ->
    case Host of
        "/" ++ _Path ->
            % Host which looks like an absolute path
            % is treated like a unix domain socket
            {local, domain_socket_path(Host, Port)};
        "@" ++ Path ->
            % Host beginning with @ is treated like
            % an abstract domain socket. The path
            % to the socket should begin with \0.
            {local, [0] ++ domain_socket_path(Path, Port)};
        _ ->
            Host
    end.

domain_socket_path(Dir, Port) ->
    Socket = ".s.PGSQL." ++ integer_to_list(Port),
    filename:join([Dir, Socket]).
