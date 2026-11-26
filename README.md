# dream_postgres_driver

`dream_postgres_driver` is a fork of [pgo](https://github.com/erleans/pgo), the PostgreSQL client by the pgo authors. It is published on Hex as `dream_postgres_driver`. The fork starts from pgo v0.20.0.

What is different from pgo:

* Names. The OTP application, the Hex package and every module have the `dream_postgres_driver` prefix (`pgo` is `dream_postgres_driver`, `pgo_pool` is `dream_postgres_driver_pool`, and so on). The application environment key, the error tag `dream_postgres_driver_error`, the trace span names and the transaction key in the process dictionary also use the new prefix. Thus `dream_postgres_driver` and `pgo` can load in the same VM.
* The `application_name` fix. A caller's `application_name` in `connection_parameters` replaces the default. The driver sends the node name only when the caller gives no name. The startup packet never holds a parameter name two times, and the caller's order stays as it is. The pool option `application_name` (atom or iodata) also sets the name. An entry in `connection_parameters` takes precedence over the pool option.
* The null byte check. PostgreSQL strings in the startup packet cannot hold a null byte. A pool whose password, user, database, application name or `connection_parameters` hold a null byte does not start: `dream_postgres_driver:start_pool/2` returns `{error, {null_byte, password}}` or `{error, {null_byte, {parameter, Name}}}`. A password given as a function is known only at connect time: each connection attempt calls the function and checks the value it returns before it sends anything. A null byte in that value stops the connection attempt with `{error, {null_byte, password}}`. The error never holds the value.
* The address check. `gen_tcp:connect/3` exits, and returns no error, for a host with a character that is not visible ASCII and for a port that is not 0 to 65535. A pool with such a host or port does not start: `dream_postgres_driver:start_pool/2` returns `{error, {invalid_host, Host}}` or `{error, {invalid_port, Port}}`.
* The DNS error. A host name that does not resolve gives the connect error `{dns_failed, Host}`. OTP gives `nxdomain` for every failed lookup, a timeout of the resolver included, so the error cannot tell why the lookup failed.
* Exact `numeric`. pg_types decodes a `numeric` to an integer or a float, and a float can lose digits. With the decode option `numeric_as_text`, a `numeric` decodes to a binary with its exact text, the same text as `value::text`: `<<"1.50">>`, `<<"-0.000000000000000000001">>`, `<<"NaN">>`, `<<"Infinity">>`. A binary for a `numeric` parameter, such as `<<"12345678901234567.89">>`, goes to the server in text format, so PostgreSQL reads it with its own `numeric_in`: the value keeps all digits and its scale. A text that is not a number gets the error of PostgreSQL, such as `{error, {pgsql_error, #{code := <<"22P02">>, message := <<"invalid input syntax for type numeric: \"abc\"">>}}}`. An integer, a float and the atoms `'NaN'`, `infinity` and `'-infinity'` encode as before.
* Exact `numeric` inside other values. With `numeric_as_text`, a `numeric` bound of a range or a multirange, a `numeric` field of a composite (named or anonymous), and the same values inside arrays and domains, also decode to their exact text. A binary for such a bound, field or array element goes to the server in the binary form of `numeric`, with all its digits and its scale. `dream_postgres_driver_numeric_text:from_text/1` makes that form. It reads the forms of `numeric_in`: decimal (`-1.50`, `.5`, `2.5e-3`, `1_000.5`), `NaN`, `Infinity`, `inf`, and the integer forms of PostgreSQL 16 and later (`0x1F`, `-0o17`, `0b_1010`). Another text is a `badarg_encoding` error.
* Extension types. pg_types has no codec for pgvector and ltree. An extension type has no fixed oid, so each module registers the send functions of the extension, and each database gets the oids of its own install:
  * `vector` is a binary of packed big-endian float4 values, 4 bytes for each dimension, and `halfvec` a binary of packed big-endian float2 values, 2 bytes for each dimension: the bytes of the wire form, so a vector of 16000 dimensions is one binary, not a list. An encode takes the same binary.
  * `sparsevec` is `{sparse_vector, Dimensions, Indices, Values}`, with the elements that are not zero: `Indices` is a binary of big-endian int32 indices from 0, in increasing order, and `Values` a binary of their big-endian float4 values. An encode takes the same term.
  * A binary that is not a whole number of values, more dimensions than int16 holds, or `Indices` and `Values` of a different count are a `badarg_encoding` error. pgvector checks the rest (1 to 16000 dimensions, no NaN or infinity, the order of the indices).
  * `ltree`, `lquery` and `ltxtquery` are binaries with the text of the value.
* `hstore` with a `null` value. pg_hstore could not send it. `dream_postgres_driver_type_hstore` sends it as the length -1.
* Extensions in any schema. The type query reads the name of each type function from `pg_proc`, without the schema, so the codec of an extension type works also when its schema is not in the `search_path`.
* Named prepared statements. Each connection prepares a query one time under a name and binds the name in later runs, in one round trip. After a schema change the server refuses the old statement before it runs (`0A000`), and outside a transaction the driver prepares it again and runs the query one more time. Inside a transaction the query gives the `0A000` error, which aborts the transaction. Each connection keeps at most `statement_cache_size` statements (512 by default). For a pooler in transaction mode, set `prepared_statements => false`: each query then asks for its description first.
* Types with no codec. A result column of a type with no codec, such as an extension type or `aclitem`, comes in text format: its value is a binary with the text of the server, as `value::text` gives it. The driver picks the format of each column from its type at the bind, and the other columns stay binary. A binary for a parameter of such a type goes in text format, and the server reads it with the input function of the type.
* A type with no codec. When a query meets an oid that is not in the type map of the pool, such as a type made after the pool started, the driver loads the types again one time for that query. When the oid is still unknown after that, the query returns `{error, #{error := unknown_oid, oid := Oid}}`. A `NULL` of such a type needs no codec. The reload uses a new connection, so it cannot see a type that an open transaction made.
* Geometric values that are not finite. An Erlang float cannot hold `NaN` or an infinity. A `point`, `line`, `lseg`, `box`, `path`, `polygon` or `circle` with such a coordinate gives `{error, #{error := badarg_decoding, reason := non_finite_coordinate, type := Name, column := Column}}`, and the connection stays usable. Before, the caller crashed.
* `gleam.toml`. With this file, a Gleam project can use a local copy of `dream_postgres_driver` as a path dependency. rebar3 does not read it. The Gleam build tool compiles the `test/` directory of a path dependency, so the Common Test suites are in `ct/` (`{ct_opts, [{dir, "ct"}]}` in `rebar.config`). `rebar3 ct` runs them as before. The test certificates stay in `test/certs`.

* Type modules. pg_types 0.6.0 cannot read some built-in PostgreSQL types. dream_postgres_driver carries a reader for each in a `dream_postgres_driver_type_*` module, until a pg_types release has it. Each module names the pg_types change that it mirrors. At start, `dream_postgres_driver_app` puts these modules first in the pg_types `modules` setting. Modules that you set stay after them, so your module replaces a dream_postgres_driver module for the same type. The carried types:
  * `oid`, the `reg*` types, `xid` and `cid` decode to an integer.
  * `timetz` is `{{Hours, Minutes, Seconds}, OffsetSecondsEastOfUTC}`.
  * `money` is an integer in the smallest unit of the currency.
  * `macaddr8` is a tuple of 8 bytes.
  * `box` is `#{point1 => #{x, y}, point2 => #{x, y}}`. `dream_postgres_driver_type_geometric` registers `box_send` and uses this module.
  * `xml`, `cstring` and `jsonpath` are binaries.
  * `pg_lsn` and `xid8` are integers.
  * `pg_snapshot` and `txid_snapshot` are `#{xmin, xmax, xip}`.
  * `void` is the atom `void`.
  * `int2vector` and `oidvector` are lists of integers.
  * A multirange is a list of ranges, in the form of pg_types ranges.
  * `tsquery` is the query tree: `{Lexeme, Weights, Prefix}`, `{'not', Q}`, `{'and', Q, Q}`, `{'or', Q, Q}`, `{phrase, Distance, Q, Q}` or `empty`.
  * `anyarray` (such as `pg_stats.most_common_vals`) is a list. The element type comes from the element oid in the array. It is read only, because PostgreSQL does not accept a parameter of type `anyarray`.

  dream_postgres_driver also replaces four pg_types readers that crash or give wrong values:
  * `dream_postgres_driver_type_range` reads a range over a type of variable length, such as `numrange` (pg_types issue #21).
  * `dream_postgres_driver_type_time` reads `24:00:00` as `{24, 0, 0}`, for `time` and `timetz`.
  * `dream_postgres_driver_type_interval` reads negative intervals and intervals of 24 hours or more. The hours can be 24 or more, and the parts have the sign of the interval (pg_types pull request #25).
  * `dream_postgres_driver_type_date` reads and writes `infinity` and `'-infinity'`.

The rest of this README is the pgo README, with the module names changed.

## pgo

[![Tests](https://github.com/erleans/pgo/actions/workflows/ct.yml/badge.svg)](https://github.com/erleans/pgo/actions/workflows/ct.yml)
[![codecov](https://codecov.io/gh/erleans/pgo/branch/main/graph/badge.svg)](https://codecov.io/gh/erleans/pgo)
[![Hex.pm](https://img.shields.io/hexpm/v/pgo.svg?style=flat)](https://hex.pm/packages/pgo)

PG...Oh god not nother Postgres client in Erlang...

## Why

* No message passing. Clients checkout the socket and use it directly.
* Binary protocol with input oids cached.
* Simple and direct. Tries to limit runtime options as much as possible.
* Instrumented with [OpenTelemetry](https://opentelemetry.io/)
* Mix apps currently too hard to use in a Rebar3 project. 

## Requirements

Erlang/OTP 26 and above.

## Use

Pools defined in the `dream_postgres_driver` application's environment start when the application starts. You can also add pools while the application runs with `dream_postgres_driver:start_pool/2`.

To try `dream_postgres_driver`, change the `host`, `database`, `user` and `password` values of `config/example.config` to those of your database. `rebar3 shell` reads this file (the `shell` setting of `rebar.config`):

### A pool in the application environment <a href="https://github.com/TrustBound/pgo/blob/1.2.0/config/example.config#L1-L14"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a> <a href="https://github.com/TrustBound/pgo/blob/1.2.0/docs/guides/usage.md#a-pool-in-the-application-environment-"><img align="right" alt="Guide: Using dream_postgres_driver" title="Guide: Using dream_postgres_driver" src="https://img.shields.io/badge/%F0%9F%93%96_read-guide-blue.svg?style=flat-square"></a>

```erlang
[
 {dream_postgres_driver, [{pools, [{dream_postgres_driver_default, #{pool_size => 5,
                             host => "127.0.0.1",
                             database => "test",
                             user => "test",
                             password => "password"}}]}]},

 {kernel,
  [{logger_level, debug},
   {logger,
    [{handler, default, logger_std_h,
      #{level => debug, formatter => {logger_formatter, #{single_line => true}}}}
    ]}]}
].
```

`dream_postgres_driver_default` is the name of the pool, and `pool_size` is the number of connections of the pool. Or start the pool with `dream_postgres_driver:start_pool/2`, which makes it a child of the `dream_postgres_driver` supervisor:

### Start a pool <a href="https://github.com/TrustBound/pgo/blob/1.2.0/ct/dream_postgres_driver_readme_SUITE.erl#L37-L42"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a> <a href="https://github.com/TrustBound/pgo/blob/1.2.0/docs/guides/usage.md#start-a-pool-"><img align="right" alt="Guide: Using dream_postgres_driver" title="Guide: Using dream_postgres_driver" src="https://img.shields.io/badge/%F0%9F%93%96_read-guide-blue.svg?style=flat-square"></a>

```erlang
    {ok, _} = application:ensure_all_started(dream_postgres_driver),
    {ok, _} = dream_postgres_driver:start_pool(dream_postgres_driver_default, #{pool_size => 1,
                                                                               host => "127.0.0.1",
                                                                               database => "test",
                                                                               user => "test",
                                                                               password => "password"}),
```

Or start a pool as a child of the supervisor of your application:

### A pool as a child of your supervisor <a href="https://github.com/TrustBound/pgo/blob/1.2.0/ct/dream_postgres_driver_readme_SUITE.erl#L52-L55"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a> <a href="https://github.com/TrustBound/pgo/blob/1.2.0/docs/guides/usage.md#a-pool-as-a-child-of-your-supervisor-"><img align="right" alt="Guide: Using dream_postgres_driver" title="Guide: Using dream_postgres_driver" src="https://img.shields.io/badge/%F0%9F%93%96_read-guide-blue.svg?style=flat-square"></a>

```erlang
    ChildSpec = #{id => dream_postgres_driver_pool,
                  start => {dream_postgres_driver_pool, start_link, [Name, PoolConfig]},
                  shutdown => 1000},
    {ok, _} = supervisor:start_child(Sup, ChildSpec),
```

Then run a query, or a transaction:

### Run a query and a transaction <a href="https://github.com/TrustBound/pgo/blob/1.2.0/ct/dream_postgres_driver_readme_SUITE.erl#L65-L70"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a> <a href="https://github.com/TrustBound/pgo/blob/1.2.0/docs/guides/usage.md#run-a-query-and-a-transaction-"><img align="right" alt="Guide: Using dream_postgres_driver" title="Guide: Using dream_postgres_driver" src="https://img.shields.io/badge/%F0%9F%93%96_read-guide-blue.svg?style=flat-square"></a>

```erlang
    #{command := select, rows := [{1}]} = dream_postgres_driver:query("select 1"),
    #{command := insert} =
        dream_postgres_driver:transaction(fun() ->
            dream_postgres_driver:query("insert into my_table (name) values ('Name 1')"),
            dream_postgres_driver:query("insert into my_table (name) values ('Name 2')")
        end),
```

## Options

The pool configuration holds the PostgreSQL connection settings, the settings of the pool, such as its size, and the defaults of the options of a query:

### The pool configuration <a href="https://github.com/TrustBound/pgo/blob/1.2.0/src/dream_postgres_driver.erl#L170-L198"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a> <a href="https://github.com/TrustBound/pgo/blob/1.2.0/docs/guides/usage.md#the-pool-configuration-"><img align="right" alt="Guide: Using dream_postgres_driver" title="Guide: Using dream_postgres_driver" src="https://img.shields.io/badge/%F0%9F%93%96_read-guide-blue.svg?style=flat-square"></a>

```erlang
-type pool_config() :: #{host => string(),
                         port => integer(),
                         user => string(),
                         password => string() | fun(() -> iodata()),
                         database => string(),
                         application_name => atom() | iodata(),

                         %% pool specific settings
                         pool_size => integer(),
                         queue_target => integer(),
                         queue_interval => integer(),
                         idle_interval => integer(),

                         %% gen_tcp socket options
                         socket_options => [gen_tcp:connect_option()],

                         %% named prepared statements (true by default), and
                         %% the most that each connection keeps (512)
                         prepared_statements => boolean(),
                         statement_cache_size => pos_integer(),

                         %% defaults for options used at query time
                         queue => boolean(),
                         trace => boolean(),
                         decode_opts => [decode_option()],

                         %% any value, kept with the pool and given back by conn_extra/1
                         extra => term()} |
                       list({atom(), string() | integer() | boolean()}).
```

A query takes its options in the third argument of `dream_postgres_driver:query/3`:

### The options of a query <a href="https://github.com/TrustBound/pgo/blob/1.2.0/src/dream_postgres_driver.erl#L154-L168"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a> <a href="https://github.com/TrustBound/pgo/blob/1.2.0/docs/guides/usage.md#the-options-of-a-query-"><img align="right" alt="Guide: Using dream_postgres_driver" title="Guide: Using dream_postgres_driver" src="https://img.shields.io/badge/%F0%9F%93%96_read-guide-blue.svg?style=flat-square"></a>

```erlang
-type decode_fun() :: fun((row(), fields()) -> row()) | undefined.

-type decode_option() :: return_rows_as_maps | {return_rows_as_maps, boolean()} |
                         column_name_as_atom | {column_name_as_atom, boolean()} |
                         numeric_as_text | {numeric_as_text, boolean()} |
                         {decode_fun, decode_fun()}.

-type pool_option() :: queue | {queue, boolean()} |
                       {timeout, timeout()} | {deadline, integer()}.
-type options() :: #{pool => atom(),
                     trace => boolean(),
                     include_statement_span_attribute => boolean(),
                     queue => boolean(),
                     decode_opts => [decode_option()],
                     pool_options => [pool_option()]}.
```

### Query Options

* `pool` (default: `dream_postgres_driver_default`): Name of the pool to use for checking out a connection to the database.
* `return_rows_as_maps` (default: `false`): When `true` each row is returned as a map of column name to value instead of a list of values.
* `column_name_as_atom` (default: `false`): If `true` converts each column name in the result to an atom.
* `numeric_as_text` (default: `false`): When `true`, each `numeric` value (also in an array, a domain, a range, a multirange or a composite) decodes to a binary with its exact decimal text, the same text as `value::text` in PostgreSQL: `<<"1.50">>`, `<<"NaN">>`, `<<"Infinity">>`, `<<"-Infinity">>`. When `false`, a `numeric` decodes to an integer or a float, and a float can lose digits.
* `decode_fun` (default: `undefined`): Optional function for performing transformations on each row in a result. It must be a 2-arity function returning a list or map for the row and takes the row (as a list or map) and a list of `#row_description_field{}` records.
* `queue` (default: `true`): Whether to wait for a connection from the pool if none are available.
* `trace` (default: `false`): `dream_postgres_driver` is instrumented with [OpenTelemetry](https://opencensus.io/) and when this option is `true` a span will be created (if sampled).

### Database Settings

* `host` (default: `127.0.0.1`): Database server hostname.
* `port` (default: 5432): Port the server is listening on.
* `user`: Username to connect to database as.
* `password`: Password for the user.
* `database`: Name of database to use.
* `ssl` (default: `false`): Whether to use SSL or not.
* `ssl_options`: List of SSL options to use if `ssl` is `true`. See the [Erlang SSL connect](http://erlang.org/doc/man/ssl.html#connect-2) options.
* `connection_parameters` (default: `[]`): List of 2-tuples, where key and value must be binary strings. You can include any Postgres connection parameter here, such as `{<<"application_name">>, <<"myappname">>}` and `{<<"timezone">>, <<"GMT">>}`.
* `application_name` (default: `node()`): The `application_name` the server shows for the connection, as an atom or iodata. An `application_name` entry in `connection_parameters` takes precedence over this option.

### Pool Settings

* `pool_size` (default: 1): Number of connections to keep open with the database
* `queue_target` (default: 50) and `queue_interval` (default: 1000): Checking out connections is handled through a queue. If it takes longer than `queue_target` to get out of the queue for longer than `queue_interval` then the `queue_target` will be doubled and checkouts will start to be dropped if that target is surpassed.
* `idle_interval` (default: 1000): The database is pinged every `idle_interval` when the connection is idle.
* `extra` (default: `undefined`): Any value. `dream_postgres_driver` does not use it. Each connection of the pool keeps it, and `dream_postgres_driver:conn_extra/1` returns it for a checked-out connection. A second `start_pool` with the same name fails and does not change it.

### Erlang TCP Socket Settings

* `socket_options` (default `[]`): Addition options to pass to `gen_tcp:connect` such as `inet6` for IPv6 support.

## Telemetry and Tracing

[OpenTelemetry](https://opentelemetry.io/) spans can be enabled for queries and transactions by either setting the `trace` to `true` for the pool:

### Trace every query of a pool <a href="https://github.com/TrustBound/pgo/blob/1.2.0/ct/dream_postgres_driver_readme_SUITE.erl#L74-L79"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a> <a href="https://github.com/TrustBound/pgo/blob/1.2.0/docs/guides/usage.md#trace-every-query-of-a-pool-"><img align="right" alt="Guide: Using dream_postgres_driver" title="Guide: Using dream_postgres_driver" src="https://img.shields.io/badge/%F0%9F%93%96_read-guide-blue.svg?style=flat-square"></a>

```erlang
    {ok, _} = dream_postgres_driver:start_pool(traced_pool, #{pool_size => 1,
                                                             host => "127.0.0.1",
                                                             database => "test",
                                                             user => "test",
                                                             password => "password",
                                                             trace => true}),
```

Or by passing `#{trace => true}` in the options for a query or transaction:

### Trace one query or transaction <a href="https://github.com/TrustBound/pgo/blob/1.2.0/ct/dream_postgres_driver_readme_SUITE.erl#L80-L84"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a> <a href="https://github.com/TrustBound/pgo/blob/1.2.0/docs/guides/usage.md#trace-one-query-or-transaction-"><img align="right" alt="Guide: Using dream_postgres_driver" title="Guide: Using dream_postgres_driver" src="https://img.shields.io/badge/%F0%9F%93%96_read-guide-blue.svg?style=flat-square"></a>

```erlang
    #{command := select, rows := [{1}]} = dream_postgres_driver:query("select 1", [], #{trace => true}),
    #{command := select} =
        dream_postgres_driver:transaction(fun() ->
            dream_postgres_driver:query("select 1")
        end, #{trace => true}),
```

Note that since this is optional the `opentelemetry` application is not included
as a dependency of `dream_postgres_driver` -- only `opentelemetry_api` is included by default. So
it must be included as a `rebar3` dependency and runtime dependency (listed in
your application's `.app.src` `applications` or the list of applications for
`relx` to include in a release).

### Listen/Notify

Use `dream_postgres_driver_notifications:start_link/1` to start a process that holds a connection to the database, and call `dream_postgres_driver_notifications:listen/2` to listen on a channel. A notification comes to the calling process as `{notification, Pid, Ref, Channel, Payload}`:

### Listen on a channel <a href="https://github.com/TrustBound/pgo/blob/1.2.0/ct/dream_postgres_driver_readme_SUITE.erl#L88-L97"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a> <a href="https://github.com/TrustBound/pgo/blob/1.2.0/docs/guides/usage.md#listen-on-a-channel-"><img align="right" alt="Guide: Using dream_postgres_driver" title="Guide: Using dream_postgres_driver" src="https://img.shields.io/badge/%F0%9F%93%96_read-guide-blue.svg?style=flat-square"></a>

```erlang
    {ok, Pid} = dream_postgres_driver_notifications:start_link(#{database => "test",
                                                                 user => "test",
                                                                 password => "password"}),
    {ok, Ref} = dream_postgres_driver_notifications:listen(Pid, <<"readme_channel">>),
    #{command := notify} = dream_postgres_driver:query("notify readme_channel, 'hello'"),
    receive
        {notification, Pid, Ref, <<"readme_channel">>, <<"hello">>} -> ok
    after 5000 ->
        ct:fail(no_notification)
    end.
```

## Running Tests

`scripts/test.sh` runs the tests as CI runs them. It starts the test servers, then runs Common Test on each supported version with coverage, the coverage report and eunit:

### Run the tests <a href="https://github.com/TrustBound/pgo/blob/1.2.0/scripts/test.sh#L6-L9"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a> <a href="https://github.com/TrustBound/pgo/blob/1.2.0/docs/guides/usage.md#run-the-tests-"><img align="right" alt="Guide: Using dream_postgres_driver" title="Guide: Using dream_postgres_driver" src="https://img.shields.io/badge/%F0%9F%93%96_read-guide-blue.svg?style=flat-square"></a>

```bash
docker compose up -d --wait
DREAM_POSTGRES_DRIVER_PORTS=5516,5517,5518,5519 rebar3 ct --cover
rebar3 cover --verbose
rebar3 eunit
```

`docker compose up -d` builds the image `dream-test-postgres:<version>` from `test/docker/Dockerfile` for PostgreSQL 16, 17, 18 and 19 when it is not there. Each image is `postgres:<version>-alpine` with pgvector (built from a pinned tag), hstore, ltree and citext. Other repositories use the same tags. The default server on port 5432 is version 17, and the servers `postgres-16` to `postgres-19` listen on ports 5516 to 5519.

## Acknowledgements

Much is owed to https://github.com/semiocast/pgsql (especially for protocol step logic) and https://github.com/epgsql/epgsql/ (especially for some decoding logic).

The pool implementation is owed to James Fish's found in `db_connection` [PR 108](https://github.com/elixir-ecto/db_connection/pull/108). While [db_connection](https://github.com/elixir-ecto/db_connection) and [postgrex](https://github.com/elixir-ecto/postgrex) as a whole were both used as inspiration as well.
