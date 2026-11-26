-module(dream_postgres_driver_type_numeric).

%% Replaces pg_numeric for the encode of a binary. pg_numeric reads a
%% number from an integer or a float, so the digits and the scale of a
%% number that a float cannot hold were lost.
%%
%% A binary is the text of a number, such as <<"12345678901234567.89">>.
%% A numeric parameter of a query goes as text, and PostgreSQL reads it
%% (see dream_postgres_driver_protocol:encode_parameter/2). This module is
%% for a numeric inside a value that goes in binary form: an element of an
%% array, a bound of a range or a multirange, a field of a composite.
%% dream_postgres_driver_numeric_text:from_text/1 converts the text to the
%% binary form with no loss. A text that is not a number is a
%% badarg_encoding error.
%%
%% An integer, a float and the atoms encode with pg_numeric, and a decode
%% is the decode of pg_numeric. The decode option numeric_as_text uses
%% dream_postgres_driver_numeric_text for the decode.

-behaviour(pg_types).

-export([init/1,
         encode/2,
         decode/2,
         type_spec/0]).

init(_Opts) ->
    {[<<"numeric_send">>], []}.

encode(Text, TypeInfo) when is_binary(Text) ->
    case dream_postgres_driver_numeric_text:from_text(Text) of
        {ok, Data} ->
            Data;
        error ->
            erlang:error(#{error => badarg_encoding,
                           module => pg_types,
                           value => Text,
                           type_info => TypeInfo})
    end;
encode(Number, TypeInfo) ->
    pg_numeric:encode(Number, TypeInfo).

decode(Binary, TypeInfo) ->
    pg_numeric:decode(Binary, TypeInfo).

type_spec() ->
    "number() | 'NaN' | infinity | '-infinity' | binary()".
