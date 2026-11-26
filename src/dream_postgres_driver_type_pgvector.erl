-module(dream_postgres_driver_type_pgvector).

%% The types of the pgvector extension: vector, halfvec and sparsevec.
%% pg_types has no module for them. An extension type has no fixed oid, so
%% the module registers the send functions of the extension, as every
%% pg_types module does, and each database gets the oids of its own
%% install.
%%
%% The terms are the packed values of the wire form, so a vector of 16000
%% dimensions is one binary and not a list of 16000 floats:
%% - vector: a binary of big-endian float4 values, 4 bytes for each
%%   dimension.
%% - halfvec: a binary of big-endian float2 values, 2 bytes for each
%%   dimension.
%% - sparsevec: {sparse_vector, Dimensions, Indices, Values}. Indices is a
%%   binary of the big-endian int32 indices of the elements that are not
%%   zero, from 0, in increasing order. Values is a binary of their
%%   big-endian float4 values, in the same order.
%%
%% An encode checks the sizes: a binary that is not a whole number of
%% values, a vector with more dimensions than int16 holds, or Indices and
%% Values with a different count are a badarg_encoding error. pgvector
%% checks the rest when it reads the value (at least 1 dimension, at most
%% 16000, no NaN or infinity, the order of the indices).

-behaviour(pg_types).

-export([init/1,
         encode/2,
         decode/2,
         type_spec/0]).

-include("dream_postgres_driver_types.hrl").
-include_lib("pg_types/include/pg_types.hrl").

-define(INT16_MAX, 16#7FFF).

init(_Opts) ->
    {[<<"vector_send">>, <<"halfvec_send">>, <<"sparsevec_send">>], []}.

%% the wire forms are those of vector_send, halfvec_send and sparsevec_send
%% of pgvector: int16 dimensions and int16 zero, then a float4 (vector) or a
%% float2 (halfvec) for each dimension. A sparsevec is int32 dimensions,
%% int32 count, int32 zero, the indices from 0 as int32, then the values as
%% float4.
encode(Values, #type_info{typsend = <<"vector_send">>}) when is_binary(Values),
                                                            byte_size(Values) rem 4 =:= 0,
                                                            byte_size(Values) div 4 =< ?INT16_MAX ->
    dense(byte_size(Values) div 4, Values);
encode(Values, #type_info{typsend = <<"halfvec_send">>}) when is_binary(Values),
                                                             byte_size(Values) rem 2 =:= 0,
                                                             byte_size(Values) div 2 =< ?INT16_MAX ->
    dense(byte_size(Values) div 2, Values);
encode({sparse_vector, Dimensions, Indices, Values}, #type_info{typsend = <<"sparsevec_send">>})
  when is_integer(Dimensions), Dimensions >= 0, Dimensions =< 16#7FFFFFFF,
       is_binary(Indices), is_binary(Values),
       byte_size(Indices) rem 4 =:= 0,
       byte_size(Indices) =:= byte_size(Values) ->
    Data = [<<Dimensions:?int32, (byte_size(Indices) div 4):?int32, 0:?int32>>, Indices, Values],
    [<<(iolist_size(Data)):?int32>> | Data].

decode(<<_Dimensions:?int16, _Unused:?int16, Values/binary>>, #type_info{typsend = Send})
  when Send =:= <<"vector_send">>; Send =:= <<"halfvec_send">> ->
    binary:copy(Values);
decode(<<Dimensions:?int32, Count:?int32, _Unused:?int32, Rest/binary>>,
       #type_info{typsend = <<"sparsevec_send">>}) ->
    Size = Count * 4,
    <<Indices:Size/binary, Values:Size/binary>> = Rest,
    {sparse_vector, Dimensions, binary:copy(Indices), binary:copy(Values)}.

type_spec() ->
    "binary() of float4 (vector) | binary() of float2 (halfvec) | "
    "{sparse_vector, Dimensions::integer(), Indices::binary() of int32, Values::binary() of float4} (sparsevec)".

%%

dense(Dimensions, Values) ->
    [<<(4 + byte_size(Values)):?int32, Dimensions:?int16, 0:?int16>>, Values].
