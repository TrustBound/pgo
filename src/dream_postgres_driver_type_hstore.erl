-module(dream_postgres_driver_type_hstore).

%% Replaces pg_hstore of pg_types 0.6.0, which cannot send a NULL value:
%% it took the size of the atom null and crashed. hstore allows a NULL
%% value (not a NULL key), and its binary form gives a NULL value the
%% length -1. The decode is that of pg_hstore: a map of binary keys to
%% binary values or null. Remove this module when a pg_types release can
%% send a NULL value.

-behaviour(pg_types).

-export([init/1,
         encode/2,
         decode/2,
         type_spec/0]).

-include("dream_postgres_driver_types.hrl").

init(_Opts) ->
    {[<<"hstore_send">>], []}.

encode(Map, _TypeInfo) when is_map(Map) ->
    Data = [<<(map_size(Map)):?int32>>
            | [[text(Key), value(Value)] || {Key, Value} <- maps:to_list(Map)]],
    [<<(iolist_size(Data)):?int32>> | Data].

decode(Binary, TypeInfo) ->
    pg_hstore:decode(Binary, TypeInfo).

type_spec() ->
    "#{binary() | string() | atom() => binary() | string() | null}".

%%

value(null) ->
    <<-1:?int32>>;
value(Value) ->
    text(Value).

text(Text) when is_binary(Text) ->
    [<<(byte_size(Text)):?int32>>, Text];
text(Text) when is_list(Text) ->
    text(unicode:characters_to_binary(Text));
text(Text) when is_atom(Text), Text =/= null ->
    text(atom_to_binary(Text, utf8)).
