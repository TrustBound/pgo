%%%-------------------------------------------------------------------
%% @doc Reads a `numeric' value as its exact decimal text.
%%
%% pg_types decodes a `numeric' to an integer or to a float, and a float
%% cannot hold every `numeric'. With the decode option `numeric_as_text',
%% dream_postgres_driver decodes each `numeric' with this module instead.
%% The text is the same text that PostgreSQL's `numeric_out' writes, thus
%% the same as `value::text': the sign, the full display scale with its
%% trailing zeros, and `NaN', `Infinity' and `-Infinity'.
%%
%% This module is not in the pg_types `modules' setting, because the
%% default decode of a `numeric' does not change.
%%
%% `from_text/1' does the other direction: it converts the text of a
%% number to the binary form that `numeric_send' writes, with no loss.
%% `dream_postgres_driver_type_numeric' uses it for a binary inside a
%% range, a multirange, a composite or an array, where the value cannot go
%% as text.
%% @end
%%%-------------------------------------------------------------------
-module(dream_postgres_driver_numeric_text).

-export([decode/2,
         to_text/1,
         from_text/1,
         type_info/1,
         container_type_info/2]).

-include_lib("pg_types/include/pg_types.hrl").

-define(NBASE_DIGITS, 4).
-define(SIGN_POSITIVE, 16#0000).
-define(SIGN_NEGATIVE, 16#4000).
-define(SIGN_NAN, 16#C000).
-define(SIGN_POSITIVE_INFINITY, 16#D000).
-define(SIGN_NEGATIVE_INFINITY, 16#F000).

%% @doc The pg_types decode function. It ignores the type info.
-spec decode(binary(), term()) -> binary().
decode(Binary, _TypeInfo) ->
    to_text(Binary).

%% @doc Converts the binary form of a `numeric' (the body that
%% `numeric_send' writes) to the text that `numeric_out' writes.
-spec to_text(binary()) -> binary().
to_text(<<_NDigits:16/unsigned, _Weight:16/signed, ?SIGN_NAN:16/unsigned, _/binary>>) ->
    <<"NaN">>;
to_text(<<_NDigits:16/unsigned, _Weight:16/signed, ?SIGN_POSITIVE_INFINITY:16/unsigned, _/binary>>) ->
    <<"Infinity">>;
to_text(<<_NDigits:16/unsigned, _Weight:16/signed, ?SIGN_NEGATIVE_INFINITY:16/unsigned, _/binary>>) ->
    <<"-Infinity">>;
to_text(<<NDigits:16/unsigned, Weight:16/signed, Sign:16/unsigned, DScale:16/unsigned,
          Digits:NDigits/binary-unit:16>>) when Sign =:= ?SIGN_POSITIVE;
                                                Sign =:= ?SIGN_NEGATIVE ->
    Coefficient = digits_to_integer(Digits, 0),
    %% the value is Coefficient * 10 ^ Exponent
    Exponent = ?NBASE_DIGITS * (Weight - NDigits + 1),
    %% the value times 10 ^ DScale, truncated as numeric_out truncates
    Scaled = shift(Coefficient, Exponent + DScale),
    Unsigned = with_scale(integer_to_binary(Scaled), DScale),
    %% PostgreSQL keeps no negative zero: numeric_out writes "-" only when
    %% a digit is not zero
    case Sign =:= ?SIGN_NEGATIVE andalso Scaled =/= 0 of
        true -> <<"-", Unsigned/binary>>;
        false -> Unsigned
    end.

%% @doc Returns the type info that decodes each `numeric' in it with this
%% module: a `numeric' (or a domain over it), and a `numeric' inside an
%% array, a composite, a range or a multirange, at any depth. Any other
%% type info comes back the same.
%%
%% The fields of a named composite are in its type info, so they change
%% here. A range, a multirange and a composite with no field types (an
%% anonymous record) find the type of a bound or a field only when they
%% decode, so this function marks them with the config `numeric_as_text',
%% and their decode calls `container_type_info/2' for each type it finds.
-spec type_info(#type_info{} | unknown_oid) -> #type_info{} | unknown_oid.
type_info(TypeInfo=#type_info{typsend = <<"numeric_send">>}) ->
    TypeInfo#type_info{module=?MODULE};
type_info(TypeInfo=#type_info{typsend=Send, comp_types=CompTypes})
  when Send =:= <<"range_send">>;
       Send =:= <<"multirange_send">>;
       Send =:= <<"record_send">> ->
    TypeInfo#type_info{config=?MODULE, comp_types=comp_types(CompTypes)};
type_info(TypeInfo=#type_info{elem_type=ElemTypeInfo=#type_info{}}) ->
    TypeInfo#type_info{elem_type=type_info(ElemTypeInfo)};
type_info(TypeInfo) ->
    TypeInfo.

%% @doc The type info that a range, a multirange or a record uses for a
%% bound or a field that it looked up when it decodes. `Config' is the
%% config of the container: with the mark of `type_info/1', a `numeric' in
%% the found type decodes to its text.
-spec container_type_info(#type_info{} | unknown_oid, term()) -> #type_info{} | unknown_oid.
container_type_info(TypeInfo, ?MODULE) ->
    type_info(TypeInfo);
container_type_info(TypeInfo, _Config) ->
    TypeInfo.

%% @doc Converts the text of a number to the binary form that
%% `numeric_send' writes, with its size first, as a pg_types encode
%% returns it. The text has the forms of PostgreSQL's `numeric_in' for a
%% decimal number: spaces around it, a sign, digits with a decimal point
%% and an exponent (`-1.50', `.5', `2.5e-3'), an underscore between two
%% digits (`1_000.5'), and `NaN', `Infinity', `inf' and their signed forms
%% in any case, and the integer forms of PostgreSQL 16 and later (`0x1F',
%% `-0o17', `0b_1010_0101'). The scale is the scale that `numeric_in'
%% gives: `1.50' keeps its two digits after the point. Any other text
%% gives `error'.
-spec from_text(binary()) -> {ok, iodata()} | error.
from_text(Text) when is_binary(Text) ->
    %% the parse is a chain of matches: a text that is not a number fails
    %% one of them
    try numeric_binary(string:lowercase(string:trim(Text, both, " \t\n\r\v\f"))) of
        Data -> {ok, [<<(iolist_size(Data)):32/integer>>, Data]}
    catch
        error:_ -> error
    end.

%%

comp_types(CompTypes) when is_list(CompTypes) ->
    [type_info(CompType) || CompType <- CompTypes];
comp_types(CompTypes) ->
    CompTypes.

numeric_binary(<<"nan">>) ->
    <<0:16, 0:16, ?SIGN_NAN:16, 0:16>>;
numeric_binary(Infinity) when Infinity =:= <<"infinity">>; Infinity =:= <<"+infinity">>;
                              Infinity =:= <<"inf">>; Infinity =:= <<"+inf">> ->
    <<0:16, 0:16, ?SIGN_POSITIVE_INFINITY:16, 0:16>>;
numeric_binary(Infinity) when Infinity =:= <<"-infinity">>; Infinity =:= <<"-inf">> ->
    <<0:16, 0:16, ?SIGN_NEGATIVE_INFINITY:16, 0:16>>;
numeric_binary(<<"-", Rest/binary>>) ->
    finite_binary(?SIGN_NEGATIVE, Rest);
numeric_binary(<<"+", Rest/binary>>) ->
    finite_binary(?SIGN_POSITIVE, Rest);
numeric_binary(Rest) ->
    finite_binary(?SIGN_POSITIVE, Rest).

%% the integer forms of PostgreSQL 16 and later: 0x, 0o and 0b, with an
%% underscore after the prefix or between two digits, and no fraction or
%% exponent. The scale is 0.
finite_binary(Sign, <<"0x", Digits/binary>>) ->
    based_binary(Sign, 16, Digits);
finite_binary(Sign, <<"0o", Digits/binary>>) ->
    based_binary(Sign, 8, Digits);
finite_binary(Sign, <<"0b", Digits/binary>>) ->
    based_binary(Sign, 2, Digits);
%% the number is Integer.Fraction * 10 ^ Exponent; its value is
%% Coefficient * 10 ^ (Exponent - length(Fraction)), and its scale is
%% length(Fraction) - Exponent, at least 0, as numeric_in gives it
finite_binary(Sign, Text) ->
    {Integer, Rest1} = digits(Text),
    {Fraction, Rest2} = case Rest1 of
                            <<".", AfterPoint/binary>> -> digits(AfterPoint);
                            _ -> {<<>>, Rest1}
                        end,
    true = byte_size(Integer) + byte_size(Fraction) > 0,
    Exponent = exponent(Rest2),
    Coefficient = binary_to_integer(<<"0", Integer/binary, Fraction/binary>>),
    DScale = max(0, byte_size(Fraction) - Exponent),
    nbase(Sign, Coefficient, Exponent - byte_size(Fraction), DScale).

based_binary(Sign, Base, Text) ->
    Digits = based_digits(Text, Base, <<>>),
    nbase(Sign, binary_to_integer(Digits, Base), 0, 0).

%% the digits of the whole text, without the underscores: an underscore
%% can come first (after the prefix) or between two digits, and is then
%% followed by a digit
based_digits(<<>>, _Base, Acc) when Acc =/= <<>> ->
    Acc;
based_digits(<<"_", D, Rest/binary>>, Base, Acc) ->
    true = is_digit(D, Base),
    based_digits(Rest, Base, <<Acc/binary, D>>);
based_digits(<<D, Rest/binary>>, Base, Acc) ->
    true = is_digit(D, Base),
    based_digits(Rest, Base, <<Acc/binary, D>>).

is_digit(D, Base) when D >= $0, D =< $9 ->
    D - $0 < Base;
is_digit(D, 16) when D >= $a, D =< $f ->
    true;
is_digit(_D, _Base) ->
    false.

%% the digits at the start, without the underscores between them
digits(Text) ->
    digits(Text, <<>>).

digits(<<D, Rest/binary>>, Acc) when D >= $0, D =< $9 ->
    digits(Rest, <<Acc/binary, D>>);
digits(<<"_", D, Rest/binary>>, Acc) when D >= $0, D =< $9, Acc =/= <<>> ->
    digits(Rest, <<Acc/binary, D>>);
digits(Rest, Acc) ->
    {Acc, Rest}.

exponent(<<>>) ->
    0;
exponent(<<"e-", Digits/binary>>) ->
    -exponent_digits(Digits);
exponent(<<"e+", Digits/binary>>) ->
    exponent_digits(Digits);
exponent(<<"e", Digits/binary>>) ->
    exponent_digits(Digits).

exponent_digits(Text) ->
    {Digits, <<>>} = digits(Text),
    binary_to_integer(Digits).

%% Coefficient * 10 ^ Exponent10 in base 10000: the exponent is made a
%% multiple of 4, the digits are cut into groups of 4, and the groups of
%% zeros at the end are dropped (the scale keeps the zeros of the text)
nbase(_Sign, 0, _Exponent10, DScale) ->
    <<0:16, 0:16, ?SIGN_POSITIVE:16, DScale:16>>;
nbase(Sign, Coefficient, Exponent10, DScale) ->
    Shift = ((Exponent10 rem ?NBASE_DIGITS) + ?NBASE_DIGITS) rem ?NBASE_DIGITS,
    Exponent4 = (Exponent10 - Shift) div ?NBASE_DIGITS,
    Groups = groups(Coefficient * pow10(Shift), []),
    Weight = length(Groups) - 1 + Exponent4,
    Digits = drop_trailing_zeros(Groups),
    [<<(length(Digits)):16, Weight:16/signed, Sign:16, DScale:16>>
     | [<<Digit:16>> || Digit <- Digits]].

groups(0, Acc) ->
    Acc;
groups(Integer, Acc) ->
    groups(Integer div 10000, [Integer rem 10000 | Acc]).

drop_trailing_zeros(Groups) ->
    lists:reverse(lists:dropwhile(fun(Group) -> Group =:= 0 end, lists:reverse(Groups))).

%%

digits_to_integer(<<>>, Acc) ->
    Acc;
digits_to_integer(<<Digit:16/unsigned, Rest/binary>>, Acc) ->
    digits_to_integer(Rest, Acc * 10000 + Digit).

shift(Integer, Places) when Places >= 0 ->
    Integer * pow10(Places);
shift(Integer, Places) ->
    Integer div pow10(-Places).

pow10(N) ->
    binary_to_integer(<<"1", (binary:copy(<<"0">>, N))/binary>>).

%% puts the decimal point before the last Scale digits, with at least one
%% digit before the point
with_scale(Digits, 0) ->
    Digits;
with_scale(Digits, Scale) ->
    Padded = pad(Digits, Scale + 1),
    IntegerSize = byte_size(Padded) - Scale,
    <<Integer:IntegerSize/binary, Fraction/binary>> = Padded,
    <<Integer/binary, ".", Fraction/binary>>.

pad(Digits, Size) when byte_size(Digits) >= Size ->
    Digits;
pad(Digits, Size) ->
    <<(binary:copy(<<"0">>, Size - byte_size(Digits)))/binary, Digits/binary>>.
