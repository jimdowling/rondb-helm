# lakeSync

lakeSync follows RonDB tables through the NDB event API and commits their changes in batches to Apache Iceberg tables: Parquet data files on S3 or an S3-compatible store, table metadata in an Iceberg REST catalog or AWS Glue. The lakeSync documentation describes the target tables, the guarantee and the metrics. This page covers the chart.

It requires RonDB 26.10 or newer.

## Enabling it

```yaml
lakesync:
  enabled: true
  catalog:
    uri: http://polaris.catalog.svc:8181/api/catalog
    warehouse: lake
    auth: oauth2
    scope: PRINCIPAL_ROLE:ALL
    credentialsSecretName: lakesync-catalog   # keys client-id, client-secret
  s3:
    endpoint: http://minio.storage.svc:9000   # leave unset for AWS S3
    region: us-east-1
    pathStyleAccess: true
    credentialsSecretName: lakesync-s3        # keys access-key, secret-key, optionally session-token
  tables:
    - database: shop
      table: orders
    - database: shop
      table: user_events
      partition: hour
```

The chart does not install a catalog or an object store, and does not create the two Secrets.

| `catalog.auth` | Keys of `catalog.credentialsSecretName` |
|---|---|
| `oauth2` | `client-id`, `client-secret` |
| `bearer` | `token` |
| `basic` | `username`, `password` |
| `none`, `sigv4` | no Secret |

## AWS S3 and Glue

```yaml
lakesync:
  catalog:
    type: glue
    warehouse: "123456789012"                 # the AWS account id
  s3:
    region: eu-north-1
    credentialsSecretName: lakesync-aws       # or an IAM role, see below
  tables:
    - database: shop
      table: orders
      target:
        namespace: [lake_shop]                # the Glue database
```

`catalog.uri` is not needed: lakeSync uses the Iceberg REST endpoint of Glue in `s3.region` and signs its requests.

The Glue database must exist and have a location (`LocationUri`). lakeSync creates a table at `<location>/<table>` and does not create databases in Glue. Without `target.namespace` the Glue database has the name of the RonDB database.

Credentials, one of:

- An IAM role for the pods through `lakesync.serviceAccountAnnotations` (for example `eks.amazonaws.com/role-arn`), with `s3.credentialsSecretName` unset.
- Keys in `s3.credentialsSecretName`. They reach the bucket and sign the requests to Glue. With temporary keys the Secret also has `session-token`. lakeSync reads the Secret when it starts, so restart the pods after replacing it.

The identity needs `glue:GetCatalog`, `glue:GetDatabase`, `glue:GetTable`, `glue:CreateTable` and `glue:UpdateTable` on the catalog, the database and its tables, and read, write, list and delete on the bucket prefix of the database's location.

## Modes

A table is copied in `append` mode unless its entry says `mode: mirror`:

```yaml
lakesync:
  tables:
    - database: shop
      table: orders          # append: every change is a row, with _op, _gci, ...
    - database: shop
      table: accounts
      mode: mirror           # the Iceberg table holds the rows RonDB holds
```

A mirror table is written with Iceberg equality deletes, which the reading engine has to support (Spark, Trino, Flink and DuckDB do). It is not partitioned, and its primary key must not have a character column. The two modes need different target tables.

## What is deployed

- A StatefulSet `lakesync` with `lakesync.replicas` pods (default 2), each with a volume of `lakesync.buffer.storageGiB` for its write-ahead log. On a multi-node cluster the pods are kept on different nodes.
- A headless Service `headless-lakesync`, so that the pods have stable names.
- A ServiceAccount `lakesync`.
- With more than one replica, a Lease `lakesync`, through which the replicas agree on who commits, and a Role that allows reading and updating that Lease and nothing else. The pods cannot create it: if the Lease is deleted, no replica commits until `helm upgrade` has made it again.
- A ConfigMap `lakesync-config` with the configuration file. A change to it restarts the pods one at a time.
- A NetworkPolicy that lets only lakeSync pods, and the selectors in `networkPolicy.lakesync.ingressSelectors`, connect to the pods. List the metrics scraper there.
- A PodDisruptionBudget when there is more than one replica.

Each pod gets an API node slot in the cluster configuration, bound to its host name, after the RDRS slots. Enabling lakeSync, or changing `lakesync.replicas`, therefore changes the cluster configuration and restarts every pod that reads it once, in a rolling fashion: management and data nodes, MySQL servers, RDRS, binlog servers and replica appliers. With RDRS login as MySQL users and a single MySQL server, logins fail while that server restarts, once the cached answers are `cacheHardTtlMs` old. With lakeSync disabled the cluster configuration is the same as without this feature.

`helm uninstall` leaves the volume claims of the lakeSync pods, with their logs. Delete them before lakeSync is installed again on a cluster that was set up anew.

## The restart witness table

lakeSync keeps one row in a table that RonDB does not log, `lakesync.restart_witness` by default (`lakesync.witnessTable`). The row survives data node restarts and is lost when the whole cluster restarts, which tells a restarted lakeSync pod whether the newest changes in its write-ahead log can still be trusted.

A cluster installed with `lakesync.enabled: true` gets the table from the MySQL setup Job. When lakeSync is enabled on a cluster that is already running, create it first, on any MySQL server of the cluster:

```sql
CREATE DATABASE IF NOT EXISTS lakesync;
CREATE TABLE IF NOT EXISTS lakesync.restart_witness (
    id INT UNSIGNED NOT NULL PRIMARY KEY,
    token BIGINT UNSIGNED NOT NULL
) ENGINE=NDB COMMENT='NDB_TABLE=NOLOGGING=1';
```

Without the table lakeSync logs a warning and works, but every restarted pod reads the newest `lakesync.sync.durabilityLagGcis` checkpoints of its log back from RonDB unless another pod holds them.

## Rolling updates and readiness

A lakeSync pod is ready when it holds every captured change that is not yet in the target tables. The StatefulSet replaces one pod at a time and waits for the new pod to be ready, so at every moment one pod holds everything.

A restarted pod becomes ready when the watermark of every table has passed the point where the pod started capturing, normally within `lakesync.sync.maxIntervalSeconds` plus a few seconds. If the catalog or the object store is unreachable, nothing can be committed, the watermark stays, and the update waits.

A pod answers `/healthz` as soon as it runs, and `/readyz` once it has read its whole log, found a data node and holds what is not committed yet. An image from before that answered no probe until the log was read: for such an image `timeoutsMinutes.lakesyncStartupProbe` (5) is how long that may take before Kubernetes restarts the container, and a large volume needs more.

`lakesync.buffer.storageGiB` sizes the volumes when they are made. An upgrade keeps the size they have; to grow them, expand the PersistentVolumeClaims, if the storage class allows it.

Secrets are read when a pod starts, and again when the catalog rejects the login. After a catalog token, a client secret or S3 keys were rotated, restart the pods (`kubectl rollout restart statefulset/lakesync`) unless the old ones stop working at that moment: S3 keys are not read again by themselves.

Alert on `lakesync_table_failing` and `lakesync_table_stopped`, which are 1 for a table that does not commit. Such a table keeps the log from being deleted. When less than a tenth of the volume is free the oldest part of the log is deleted, which `lakesync_log_dropped_bytes_total` counts, and the table reads that range back from RonDB or stops, as its `onGap` says.

Three changes need more than a rolling update:

- **An image with another log format.** A lakeSync version says in its release notes when it cannot read the log of the one before. The first restarted pod then stops with an error on its kept volume, and the update stops there. Stop all pods, delete their volume claims and upgrade: what was not committed, and what changes in between, is read back as after any stop of every pod.
- **Fewer replicas.** The pod that goes away may hold changes that no other pod captured. Before lowering `lakesync.replicas`, wait until the remaining pods are ready and `lakesync_watermark_gci` of every table has passed the `lakesync_last_captured_gci` that the departing pod had when the others became ready. Otherwise the remaining pods take what only it held as a gap.
- **Another `lakesync.port`.** Pods with the old port cannot reach pods with the new one, so the first restarted pod does not become ready and the update stops. Scale the StatefulSet to 0, upgrade, and let the upgrade start the pods together. The changes made in between are read back as after any stop of every pod.

With `lakesync.replicas: 1` nothing captures while the pod restarts. lakeSync reads the rows written in that time back from RonDB; deletes and overwritten versions of that time are lost.

## Sizing

- **Volume.** The log holds the changes of every followed table from the oldest uncommitted one on. Size `lakesync.buffer.storageGiB` for the longest outage of the catalog or the object store that must not lose changes. A change takes its row image plus 19 bytes: with rows of 150 bytes and 147,000 changes a second the log grew by 28 MB a second while the catalog was away. A table without changes keeps the log of the other tables until its next empty commit, which comes after `lakesync.sync.idleCheckpointSeconds`, or sooner once that log has reached `lakesync.sync.idleCheckpointLogBytes`.
- **CPU.** With rows of 150 bytes the committing replica used about 4 microseconds of CPU a change and the other replica 3: 1.1 and 0.8 cores at 349,000 changes a second. The measurements are in lakeSync's README under "Throughput".
- **Data nodes.** A data node sends every change of a followed table to each replica, with the row as it was and as it is. In the measurements this took 5 to 10 percent of the throughput of single-row transactions and up to a quarter of that of 100-row transactions. While more than `OverloadLimit` bytes wait to be sent to a replica, by default 80 percent of the connection's `SendBufferMemory` of 8 MB, RonDB refuses writes with the temporary error 1218, and `LQHKEY_OVERLOAD_SUBSCRIBER` in `ndbinfo.counters` counts them. It happened from 295,000 changes a second on with two data nodes of 8 CPUs. `rondbConfig.SendBufferMemory` sets the buffer of every connection: with `32M` the first refused write came at 330,000 changes a second, and each data node had 734 MB less `DataMemory` (of 6,000 MiB). A second send thread, set with `rondbConfig.ThreadConfig`, lowered the rate by 5 to 10 percent and brought the refusals back earlier; the busiest thread of a data node at these rates is its main thread.
- **Memory.** A commit holds at most 65,536 rows or 32 MiB of row images per partition before it writes them out, plus the Parquet writer's buffers. `lakesync.buffer.eventBufferMaxBytes` bounds the NDB API's event buffer.
- **Memory of mirror tables.** A commit of a mirror table holds the last image of every key that changed since the last commit. A commit is cut at a checkpoint boundary once these images exceed 256 MiB, so the bound is 256 MiB plus the changes of one checkpoint. A read of the whole table after a gap or on the first load holds the changes captured while it reads, and is not bounded: size `resources.limits.memory.lakesyncMiB` for the changes of the largest mirror table during such a read, with the committing pod working on one table at a time.
- **Commit frequency.** A reader of the Iceberg table sees a change after `lakesync.sync.maxIntervalSeconds`, plus `lakesync.sync.durabilityLagGcis` checkpoints of two seconds, plus the commit: 12 to 15 seconds at the median and 24 at most with an interval of 10 seconds. One snapshot per table per interval is what the catalog must keep. Expire snapshots with the catalog's or another engine's maintenance, keeping at least an hour of history.

## Values

See `lakesync` in [values.schema.json](../values.schema.json) for every setting and its default.
