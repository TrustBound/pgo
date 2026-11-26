#!/bin/sh
# The tests as CI runs them: the test servers, Common Test on each
# supported PostgreSQL version with coverage, the coverage report, then
# eunit.
set -eu
docker compose up -d --wait
DREAM_POSTGRES_DRIVER_PORTS=5516,5517,5518,5519 rebar3 ct --cover
rebar3 cover --verbose
rebar3 eunit
