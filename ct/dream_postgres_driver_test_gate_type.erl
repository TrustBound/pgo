-module(dream_postgres_driver_test_gate_type).

%% A pg_types module for the tests that registers no type. pg_types calls
%% init/1 of each module when it builds the type map, after the type
%% server read pg_type and before the load ends. When a test closes the
%% gate, init/1 tells the test and waits for release, so the test can act
%% while a load is in that state.

-export([init/1,
         close/0,
         open/1]).

init(_Parameters) ->
    case persistent_term:get(?MODULE, open) of
        {closed, Test} ->
            persistent_term:put(?MODULE, open),
            Test ! {gate_waiting, self()},
            receive gate_release -> ok end;
        open ->
            ok
    end,
    {[], []}.

%% the next init/1 waits; the caller gets {gate_waiting, Pid}
close() ->
    persistent_term:put(?MODULE, {closed, self()}).

open(Waiting) ->
    Waiting ! gate_release,
    ok.
