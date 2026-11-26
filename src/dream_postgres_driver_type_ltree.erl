-module(dream_postgres_driver_type_ltree).

%% The types of the ltree extension: ltree, lquery and ltxtquery. pg_types
%% has no module for them. An extension type has no fixed oid, so the
%% module registers the send functions of the extension (ltree_send,
%% lquery_send, ltxtq_send), and each database gets the oids of its own
%% install.
%%
%% Each type is sent as a version byte, 1, and then the text of the value.
%% The term is the text as a binary, for example <<"top.science">>.

-behaviour(pg_types).

-export([init/1,
         encode/2,
         decode/2,
         type_spec/0]).

-include("dream_postgres_driver_types.hrl").

-define(VERSION, 1).

init(_Opts) ->
    {[<<"ltree_send">>, <<"lquery_send">>, <<"ltxtq_send">>], []}.

encode(Text, _TypeInfo) when is_binary(Text) ->
    [<<(byte_size(Text) + 1):?int32, ?VERSION:?int8>>, Text].

decode(<<?VERSION:?int8, Text/binary>>, _TypeInfo) ->
    Text.

type_spec() ->
    "binary()".
