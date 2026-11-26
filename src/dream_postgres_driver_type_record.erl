-module(dream_postgres_driver_type_record).

%% Replaces pg_record of pg_types 0.6.0, for the decode option
%% numeric_as_text. The encode and the decode are those of pg_record, with
%% two changes:
%%
%% - A record with no field types in its type info (an anonymous record,
%%   such as row(1.5, 'x'), or a domain over a composite) finds the type of
%%   each field by the oid in the value. With numeric_as_text, a numeric
%%   among these fields decodes to its exact text, as a numeric field of a
%%   named composite does.
%% - A field oid with no type in the type map is an unknown_oid error with
%%   the oid, not a badmatch.

-behaviour(pg_types).

-export([init/1,
         encode/2,
         decode/2,
         type_spec/0]).

-include("dream_postgres_driver_types.hrl").
-include_lib("pg_types/include/pg_types.hrl").

init(_Opts) ->
    {[<<"record_send">>], []}.

encode(Tuple, #type_info{comp_types=CompTypes}) when is_tuple(Tuple), is_list(CompTypes) ->
    Data = encode_fields(tuple_to_list(Tuple), CompTypes),
    [<<(iolist_size(Data) + 4):?int32, (tuple_size(Tuple)):?int32>> | Data].

decode(<<_Count:?int32, Data/binary>>, #type_info{comp_types=CompTypes})
  when is_list(CompTypes), CompTypes =/= [] ->
    list_to_tuple(decode_fields(Data, CompTypes));
decode(<<_Count:?int32, Data/binary>>, #type_info{pool=Pool, config=Config}) ->
    list_to_tuple(decode_fields_by_oid(Data, Pool, Config)).

type_spec() ->
    "tuple()".

%%

encode_fields([], []) ->
    [];
encode_fields([null | Values], [#type_info{oid=Oid} | CompTypes]) ->
    [<<Oid:?int32, -1:?int32>> | encode_fields(Values, CompTypes)];
encode_fields([Value | Values], [TypeInfo=#type_info{oid=Oid, module=Module} | CompTypes]) ->
    [<<Oid:?int32>>, Module:encode(Value, TypeInfo) | encode_fields(Values, CompTypes)].

decode_fields(<<>>, []) ->
    [];
decode_fields(<<_Oid:?int32, -1:?int32, Rest/binary>>, [_ | CompTypes]) ->
    [null | decode_fields(Rest, CompTypes)];
decode_fields(<<Oid:?int32, Size:?int32, Field:Size/binary, Rest/binary>>,
              [TypeInfo | CompTypes]) ->
    [decode_field(Field, TypeInfo, Oid) | decode_fields(Rest, CompTypes)].

decode_fields_by_oid(<<>>, _Pool, _Config) ->
    [];
decode_fields_by_oid(<<_Oid:?int32, -1:?int32, Rest/binary>>, Pool, Config) ->
    [null | decode_fields_by_oid(Rest, Pool, Config)];
decode_fields_by_oid(<<Oid:?int32, Size:?int32, Field:Size/binary, Rest/binary>>, Pool, Config) ->
    TypeInfo = dream_postgres_driver_numeric_text:container_type_info(
                 pg_types:lookup_type_info(Pool, Oid), Config),
    [decode_field(Field, TypeInfo, Oid) | decode_fields_by_oid(Rest, Pool, Config)].

decode_field(_Field, unknown_oid, Oid) ->
    erlang:error(#{error => unknown_oid,
                   module => dream_postgres_driver_protocol,
                   oid => Oid});
decode_field(Field, TypeInfo=#type_info{module=Module}, _Oid) ->
    Module:decode(Field, TypeInfo).
