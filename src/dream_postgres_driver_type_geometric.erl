-module(dream_postgres_driver_type_geometric).

%% The seven geometric types: point, line, lseg, box, path, polygon and
%% circle. PostgreSQL keeps NaN and Infinity in a coordinate, but an Erlang
%% float cannot hold them, and the pg_types decoders matched them with a
%% float pattern, so a value with such a coordinate crashed the caller.
%%
%% This module checks each coordinate first. A coordinate that is not
%% finite raises a badarg_decoding error with the reason
%% non_finite_coordinate and the name of the type, and the query returns
%% it as {error, Error}. A finite value decodes as before, with the module
%% of pg_types (or dream_postgres_driver_type_box for box). An encode is
%% unchanged.

-behaviour(pg_types).

-export([init/1,
         encode/2,
         decode/2,
         type_spec/0]).

-include("dream_postgres_driver_types.hrl").
-include_lib("pg_types/include/pg_types.hrl").

init(_Opts) ->
    {[Send || {Send, _} <- modules()], []}.

encode(Value, TypeInfo=#type_info{typsend=Send}) ->
    (module(Send)):encode(Value, TypeInfo).

decode(Binary, TypeInfo=#type_info{typsend=Send, name=Name}) ->
    case lists:all(fun is_finite/1, coordinates(Send, Binary)) of
        true ->
            (module(Send)):decode(Binary, TypeInfo);
        false ->
            erlang:error(#{error => badarg_decoding,
                           module => dream_postgres_driver_protocol,
                           reason => non_finite_coordinate,
                           type => Name,
                           value => Binary})
    end.

type_spec() ->
    "the term of the pg_types module of the type".

%%

modules() ->
    [{<<"point_send">>, pg_point},
     {<<"line_send">>, pg_line},
     {<<"lseg_send">>, pg_line_segment},
     {<<"box_send">>, dream_postgres_driver_type_box},
     {<<"path_send">>, pg_path},
     {<<"poly_send">>, pg_polygon},
     {<<"circle_send">>, pg_circle}].

module(Send) ->
    {Send, Module} = lists:keyfind(Send, 1, modules()),
    Module.

%% the float8 words of a value: a path has a closed flag and a count before
%% its points, a polygon has a count, the other types are only float8 words
coordinates(<<"path_send">>, <<_Closed:?int8, _Count:?int32, Points/binary>>) ->
    words(Points);
coordinates(<<"poly_send">>, <<_Count:?int32, Points/binary>>) ->
    words(Points);
coordinates(_Send, Binary) ->
    words(Binary).

words(Binary) ->
    [Word || <<Word:8/binary>> <= Binary].

%% an IEEE 754 double with all exponent bits set is NaN or an infinity
is_finite(<<_Sign:1, 2047:11, _Fraction:52>>) ->
    false;
is_finite(_Word) ->
    true.
