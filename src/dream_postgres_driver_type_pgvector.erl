-module(dream_postgres_driver_type_pgvector).

%% The types of the pgvector extension: vector, halfvec and sparsevec.
%% pg_types has no module for them. An extension type has no fixed oid, so
%% the module registers the send functions of the extension, as every
%% pg_types module does, and each database gets the oids of its own
%% install.
%%
%% Terms:
%% - vector: a list of floats, one for each dimension.
%% - halfvec: a list of floats, one for each dimension. A float that a
%%   16-bit float cannot hold exactly is rounded to the nearest one.
%% - sparsevec: {sparse_vector, Dimensions, [{Index, Value}]}, with the
%%   elements that are not zero. Index starts at 1, as in the text form
%%   '{1:0.5,3:2}/5' of pgvector, and the list is in the order of the
%%   index.
%%
%% An encode also takes integers as values. pgvector checks the rest
%% (dimensions, NaN, order of the indices) when it reads the value.

-behaviour(pg_types).

-export([init/1,
         encode/2,
         decode/2,
         type_spec/0]).

-include("dream_postgres_driver_types.hrl").
-include_lib("pg_types/include/pg_types.hrl").

%% the largest finite float4 and float2 values
-define(FLOAT4_MAX, 3.4028234663852886e38).
-define(FLOAT2_MAX, 65504.0).

init(_Opts) ->
    {[<<"vector_send">>, <<"halfvec_send">>, <<"sparsevec_send">>], []}.

%% the wire forms are those of vector_send, halfvec_send and sparsevec_send
%% of pgvector: int16 dimensions and int16 zero, then a float4 (vector) or a
%% float2 (halfvec) for each dimension. A sparsevec is int32 dimensions,
%% int32 count, int32 zero, the indices from 0 as int32, then the values as
%% float4.
encode(Values, #type_info{typsend = <<"vector_send">>}) when is_list(Values) ->
    Data = [<<(length(Values)):?int16, 0:?int16>> | [float4(V) || V <- Values]],
    [<<(iolist_size(Data)):?int32>> | Data];
encode(Values, #type_info{typsend = <<"halfvec_send">>}) when is_list(Values) ->
    Data = [<<(length(Values)):?int16, 0:?int16>> | [float2(V) || V <- Values]],
    [<<(iolist_size(Data)):?int32>> | Data];
encode({sparse_vector, Dimensions, Elements}, #type_info{typsend = <<"sparsevec_send">>})
  when is_integer(Dimensions), is_list(Elements) ->
    Pairs = lists:keysort(1, [element_pair(Element) || Element <- Elements]),
    Data = [<<Dimensions:?int32, (length(Pairs)):?int32, 0:?int32>>,
            [Index || {_, Index, _} <- Pairs],
            [Value || {_, _, Value} <- Pairs]],
    [<<(iolist_size(Data)):?int32>> | Data].

decode(<<_Dimensions:?int16, _Unused:?int16, Floats/binary>>, #type_info{typsend = <<"vector_send">>}) ->
    [F || <<F:32/big-float>> <= Floats];
decode(<<_Dimensions:?int16, _Unused:?int16, Floats/binary>>, #type_info{typsend = <<"halfvec_send">>}) ->
    [F || <<F:16/big-float>> <= Floats];
decode(<<Dimensions:?int32, Count:?int32, _Unused:?int32, Rest/binary>>,
       #type_info{typsend = <<"sparsevec_send">>}) ->
    IndexSize = Count * 4,
    <<Indices:IndexSize/binary, Values/binary>> = Rest,
    {sparse_vector, Dimensions,
     lists:zip([I + 1 || <<I:?int32>> <= Indices],
               [F || <<F:32/big-float>> <= Values])}.

type_spec() ->
    "[number()] (vector, halfvec) | {sparse_vector, Dimensions::integer(), [{Index::pos_integer(), number()}]} (sparsevec)".

%%

float4(V) when is_number(V), abs(V) =< ?FLOAT4_MAX ->
    <<V:32/big-float>>.

float2(V) when is_number(V), abs(V) =< ?FLOAT2_MAX ->
    <<V:16/big-float>>.

%% {Index, encoded index, encoded value}
element_pair({Index, Value}) when is_integer(Index), Index >= 1 ->
    {Index, <<(Index - 1):?int32>>, float4(Value)}.
