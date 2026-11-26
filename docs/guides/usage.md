# Using dream_postgres_driver

The examples of the README, each with a short explanation. Each example is a copy of a test, and the tests run it on each supported PostgreSQL version.

## A pool in the application environment

A pool in the environment of the `dream_postgres_driver` application starts when the application starts.

### A pool in the application environment <a href="https://github.com/TrustBound/pgo/blob/1.2.0/config/example.config#L1-L14"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a>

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

## Start a pool

`dream_postgres_driver:start_pool/2` starts a pool as a child of the supervisor of the `dream_postgres_driver` application.

### Start a pool <a href="https://github.com/TrustBound/pgo/blob/1.2.0/ct/dream_postgres_driver_readme_SUITE.erl#L37-L42"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a>

```erlang
    {ok, _} = application:ensure_all_started(dream_postgres_driver),
    {ok, _} = dream_postgres_driver:start_pool(dream_postgres_driver_default, #{pool_size => 1,
                                                                               host => "127.0.0.1",
                                                                               database => "test",
                                                                               user => "test",
                                                                               password => "password"}),
```

## A pool as a child of your supervisor

A pool can also be a child of the supervisor of your application. `Name` is the name of the pool and `PoolConfig` its configuration.

### A pool as a child of your supervisor <a href="https://github.com/TrustBound/pgo/blob/1.2.0/ct/dream_postgres_driver_readme_SUITE.erl#L52-L55"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a>

```erlang
    ChildSpec = #{id => dream_postgres_driver_pool,
                  start => {dream_postgres_driver_pool, start_link, [Name, PoolConfig]},
                  shutdown => 1000},
    {ok, _} = supervisor:start_child(Sup, ChildSpec),
```

## Run a query and a transaction

`dream_postgres_driver:query/1` runs a query on a connection of the default pool. In `dream_postgres_driver:transaction/1`, each query runs on one connection, in one transaction, and the transaction gives the result of its function.

### Run a query and a transaction <a href="https://github.com/TrustBound/pgo/blob/1.2.0/ct/dream_postgres_driver_readme_SUITE.erl#L65-L70"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a>

```erlang
    #{command := select, rows := [{1}]} = dream_postgres_driver:query("select 1"),
    #{command := insert} =
        dream_postgres_driver:transaction(fun() ->
            dream_postgres_driver:query("insert into my_table (name) values ('Name 1')"),
            dream_postgres_driver:query("insert into my_table (name) values ('Name 2')")
        end),
```

## The pool configuration

The type of the pool configuration in `dream_postgres_driver`.

### The pool configuration <a href="https://github.com/TrustBound/pgo/blob/1.2.0/src/dream_postgres_driver.erl#L170-L198"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a>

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

## The options of a query

The types of the options of a query in `dream_postgres_driver`.

### The options of a query <a href="https://github.com/TrustBound/pgo/blob/1.2.0/src/dream_postgres_driver.erl#L154-L168"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a>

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

## Trace every query of a pool

With `trace => true` in the pool configuration, each query and transaction of the pool has an OpenTelemetry span.

### Trace every query of a pool <a href="https://github.com/TrustBound/pgo/blob/1.2.0/ct/dream_postgres_driver_readme_SUITE.erl#L74-L79"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a>

```erlang
    {ok, _} = dream_postgres_driver:start_pool(traced_pool, #{pool_size => 1,
                                                             host => "127.0.0.1",
                                                             database => "test",
                                                             user => "test",
                                                             password => "password",
                                                             trace => true}),
```

## Trace one query or transaction

With `#{trace => true}` in its options, one query or transaction has a span.

### Trace one query or transaction <a href="https://github.com/TrustBound/pgo/blob/1.2.0/ct/dream_postgres_driver_readme_SUITE.erl#L80-L84"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a>

```erlang
    #{command := select, rows := [{1}]} = dream_postgres_driver:query("select 1", [], #{trace => true}),
    #{command := select} =
        dream_postgres_driver:transaction(fun() ->
            dream_postgres_driver:query("select 1")
        end, #{trace => true}),
```

## Listen on a channel

A notification comes to the process that called `listen/2` as `{notification, Pid, Ref, Channel, Payload}`.

### Listen on a channel <a href="https://github.com/TrustBound/pgo/blob/1.2.0/ct/dream_postgres_driver_readme_SUITE.erl#L88-L97"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a>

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

## Run the tests

`scripts/test.sh` runs the tests as CI runs them.

### Run the tests <a href="https://github.com/TrustBound/pgo/blob/1.2.0/scripts/test.sh#L6-L9"><img align="right" alt="Tested snippet" src="https://img.shields.io/badge/%F0%9F%A7%AA_tested-snippet-lightgreen.svg?style=flat-square"></a>

```bash
docker compose up -d --wait
DREAM_POSTGRES_DRIVER_PORTS=5516,5517,5518,5519 rebar3 ct --cover
rebar3 cover --verbose
rebar3 eunit
```

## Named prepared statements and schema changes

Each connection prepares a query one time under a name, and a later run binds the name in one round trip. After a schema change, the server refuses the bind of the old statement before it runs (`0A000`). Outside a transaction, the driver then prepares the statement again and runs the query one more time: the caller gets the value of the new type, and a write runs one time. Inside a transaction, the `0A000` error aborts the transaction, and the query gives that error: nothing ran, so roll the transaction back and run it again.

A pooler in transaction mode, such as PgBouncer before 1.21, cannot keep a named statement. For it, set `prepared_statements => false` in the pool configuration: each query then asks for the description of its statement first, one more round trip, and its formats always come from the current types.
