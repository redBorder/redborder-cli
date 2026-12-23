# rbcli: commands for the cluster of managers

These commands check the cluster of managers from any of its managers: the state of every manager, chef-client,
zookeeper, kafka, S3 (SeaweedFS), the virtual IPs and `/etc/hosts`. They were added in redborder-cli 7.2.0
(task #27615); `rbcli service list [<node>|all]` comes from 7.1.0 (#27613).

| Command | What it shows |
|---|---|
| [`rbcli cluster status [-x]`](#rbcli-cluster-status) | Every manager: serf, member id, sync IP, mode, chef server role, last chef run, topology |
| [`rbcli cluster versions [-d]`](#rbcli-cluster-versions) | redborder packages and cookbooks of every manager |
| [`rbcli cluster members [list\|retire <manager> [-y]]`](#rbcli-cluster-members) | Members of the cluster, retire a manager |
| [`rbcli chef status [<node>\|all] [-r N]`](#rbcli-chef-status) | Last chef-client runs, and if one is running |
| [`rbcli chef run [<node>\|all] [-w]`](#rbcli-chef-run) | Start a chef-client run, and wait for its result |
| [`rbcli zookeeper status [<node>\|all]`](#rbcli-zookeeper-status) | Mode, myid and servers of zookeeper, problems of the ensemble |
| [`rbcli kafka status [-l]`](#rbcli-kafka-status) | Brokers, partitions without leader or under replicated, consumer lag |
| [`rbcli s3 status [-v] [-W]`](#rbcli-s3-status) | SeaweedFS cluster and a write test |
| [`rbcli vip list`](#rbcli-vip-list) | Virtual IPs: manager that has each one, keepalived priorities, real servers |
| [`rbcli hosts check [<node>\|all]`](#rbcli-hosts-check) | `/etc/hosts` up to date, and what every `<manager>.node` resolves to |
| [`rbcli service list [<node>\|all]`](#rbcli-service-list) | Services of this node, of another manager or of every manager |

## Common behaviour

- **Only in the managers.** In other nodes (proxy, IPS...) they say `... is only available in the managers` and exit
  with 1. `rbcli service list` without arguments works in every node, as before.
- **`<node>|all`.** Without it the command checks this node; `<node>` is a manager of the cluster (serf) and `all`
  is every manager. An unknown node gives the list of managers and exit code 1:
  ```
  # rbcli chef status bogus
  bogus is not a manager of the cluster (rbmanegron1, rbmanegron3 or all)
  ```
- **Exit code.** 0 when no problem is found, 1 when there is one (2 in `s3 status` for errors), so they can be used
  in scripts and checks. Warnings (an even zookeeper ensemble, packages with different versions) do not change it.
- **Summary.** The commands end with one line per problem found: `OK`, `WARNING` or `ERROR`.
- **`-n`, `--no-color`.** Every command accepts it (also useful to save the output in a file).
- **How the managers are checked.** Over ssh (`/root/.ssh/rsa`), every manager at the same time: 5 seconds to
  connect and 60 seconds per manager. A manager that does not answer is shown as `unreachable`, with the error at the
  end, and the others are still shown. Only the lines of the script that rbcli runs there are read: warnings of
  systemctl, a motd or anything else in the output do not break the result.
- **Retired managers.** A manager that left serf and is not an active member of the cluster (it was retired with
  `rbcli cluster members retire`) is not shown.

---

## rbcli cluster status

The state of the cluster in one screen, one row per manager, ordered by member id. It is the first command to run
after an installation, an upgrade or a change of the cluster. `rbcli cluster` alone runs it.

```
# rbcli cluster status -x
-------------------------------------------------------------------------------------------------------------------------------------------------------------
Manager      Serf   Member  Sync IP       Mode  Chef server  Last chef run                      Topology  redborder-manager  cookbook-rb-manager  redborder-cli
-------------------------------------------------------------------------------------------------------------------------------------------------------------
rbmanegron1  alive  1       10.1.222.222  full  primary      ok 5min ago (23 updated)           complete  13.1.0-1.el9.rb    13.2.0-1.el9.rb      7.0.0-1.el9.rb
rbmanegron3  alive  4       10.1.222.225  full  secondary    running, ok 6min ago (21 updated)  complete  13.1.0-1.el9.rb    13.2.0-1.el9.rb      7.0.0-1.el9.rb
-------------------------------------------------------------------------------------------------------------------------------------------------------------
OK      2 managers, no problems found
```

| Column | Source | Problem when |
|---|---|---|
| Serf | `serf members` | not `alive` |
| Member | `cluster_members` data bag (`rbcli cluster members`) | `none`: the manager is not an active member |
| Sync IP | the member, or the chef node | |
| Mode | serf tag `mode` | |
| Chef server | `/etc/redborder/chef-server-primary` and `opscode-erchef`, as cookbook-cinc-server | `unknown`: no mark and erchef stopped, but the node is or was a chef server (#27577) |
| Last chef run | journal of chef-client and `/var/chef/cache/cinc-stacktrace.out` | the last run failed (green: less than 30 minutes ago, yellow: older) |
| Topology | node attribute `redborder.cluster_members.degraded` (cookbook-rb-manager, #27592) | `degraded`: the last run could not read the whole topology, and zookeeper, seaweedfs and keepalived kept the one they had. The reasons are shown in the summary |

| Option | |
|---|---|
| `-x`, `--extended` | Also the versions of redborder-manager, cookbook-rb-manager and redborder-cli |

Different versions of those three packages in the managers are shown as a warning: see
[`rbcli cluster versions`](#rbcli-cluster-versions).

## rbcli cluster versions

The versions of every `redborder-*` and `cookbook-*` package of every manager. The packages that are not the same in
every manager come first, in yellow. Useful during an upgrade, to see which manager is behind.

```
# rbcli cluster versions -d
----------------------------------------------------
Package                rbmanegron1     rbmanegron3
----------------------------------------------------
redborder-cinc-server  1.0.0-1.el9.rb  not installed
----------------------------------------------------
WARNING 1 packages with different versions
```

| Option | |
|---|---|
| `-d`, `--differences` | Only the packages that are not the same in every manager |

## rbcli cluster members

The members of the cluster (`cluster_members` data bag): it runs `rb_cluster_members.sh` (redborder-manager), with
the same options and confirmations.

```
# rbcli cluster members
ID     NAME                           SYNC IP          STATE    JOINED
1      rbmanegron1                    10.1.222.222     active   2026-12-23T11:32:35Z
2      rbmanegron2                    10.1.222.223     retired  2026-12-23T11:53:53Z
3      rbmanegron3                    10.1.222.224     retired  2026-12-23T12:48:38Z
4      rbmanegron3                    10.1.222.225     active   2026-12-23T14:28:54Z
```

`rbcli cluster members retire <manager>` removes a manager from the cluster for good: run it from another manager,
after the retired one is switched off or reinstalled. It asks for confirmation; `-y` skips it, except for a manager
that is still alive in serf: then its name has to be typed. Its chef node, client and role are saved in
`/var/lib/redborder/retired_managers/<manager>_<date>` and deleted from the chef server.

At the end, `retire` offers to move the kafka partitions of the retired manager to the other brokers: the
partitions that were only in its broker are lost otherwise (see
[Partitions in a broker that left the cluster](#partitions-in-a-broker-that-left-the-cluster)).

`rbcli cluster members kafka [-y]` does only that, at any time (redborder-manager 13.3.0 or later):

```
# rbcli cluster members kafka
kafka: 62 partitions have replicas in brokers that are not in the cluster (brokers: 1001,1004).
  62 of them have no leader: nothing can be written or read in them. They get a new
  leader in the brokers of the cluster and start empty: their data was only in those brokers.
    __consumer_offsets             25 partitions
    rb_bi                          1 partitions
    ...
Move them to the brokers of the cluster now? (y/n): y
  reassignments in progress cancelled: 1
  reassignment started: 62 partitions
  leaders elected for the partitions without leader
  done: every partition is in the brokers of the cluster
```

## rbcli chef status

The last runs of the chef-client daemon (from its journal), and if a run is in progress now. `rbcli chef` alone runs
it for this node.

```
# rbcli chef status all -r 2
rbmanegron1
---------------------------------------------------------
Start                Duration  Updated  Result  Finished
---------------------------------------------------------
2026-12-23 16:35:52  1m26s     23       ok      13min ago
2026-12-23 16:43:37  1m22s     23       ok      5min ago
---------------------------------------------------------

rbmanegron3
--------------------------------------------------------
Start                Duration  Updated  Result  Finished
--------------------------------------------------------
2026-12-23 16:43:09  1m8s      21       ok      6min ago
2026-12-23 16:49:28  1m9s      21       ok      4s ago
--------------------------------------------------------
```

A run by hand (`cinc-client --no-fork`) is not in the journal of the daemon, but if it fails it leaves
`/var/chef/cache/cinc-stacktrace.out`: a stacktrace newer than the last run of the daemon is shown as a failed run,
with its error:

```
ERROR   the last run failed (2026-12-23 16:36:38): Chef::Exceptions::ResourceNotFound: keepalived_config[Configure keepalived] (rb-manager::configure line 148) ...
        see /var/chef/cache/cinc-stacktrace.out and journalctl -u chef-client
```

| Option | |
|---|---|
| `-r N`, `--runs N` | Number of runs to show (default 5) |

## rbcli chef run

Starts a chef-client run in the managers: it sends USR1 to the chef-client daemon, as `rb_wakeup_chef.sh`. A
manager that already has a run in progress is not touched (a warning says so).

```
# rbcli chef run rbmanegron3 -w
OK      rbmanegron3: chef-client run started
waiting for the runs of rbmanegron3...
OK      rbmanegron3: run finished in 1m8s, 21 resources updated
```

| Option | |
|---|---|
| `-w`, `--wait` | Wait for the runs (at most 30 minutes) and show their result. Exit code 1 if one fails |

## rbcli zookeeper status

Without node, `zkServer.sh status` of this node, as before. With `<node>` or `all`, a table with the mode (`srvr`),
myid and servers of `zoo.cfg` of every manager:

```
# rbcli zookeeper status all
-------------------------------------------------------------------------------------------------------------
Manager      Mode      myid  Zxid         Connections  Outstanding  Servers (zoo.cfg)
-------------------------------------------------------------------------------------------------------------
rbmanegron1  leader    1     0x3000010c2  22           0            server.1=rbmanegron1 server.4=rbmanegron3
rbmanegron3  follower  4     0x3000010c2  7            0            server.1=rbmanegron1 server.4=rbmanegron3
-------------------------------------------------------------------------------------------------------------
WARNING 2 servers in the ensemble: it tolerates 0 down, the same as 1 server (an odd number is better)
```

Problems found:
- a manager whose zookeeper does not answer;
- the myid of a manager is not its `server.<id>` of `zoo.cfg`;
- with `all`: no leader, more than one leader, or managers with different servers in `zoo.cfg`;
- warning: an even number of servers (an ensemble of N tolerates (N-1)/2 servers down).

## rbcli kafka status

The state of kafka, asked to `kafka.service:9092` (the result is the same from any manager):

- the brokers, compared with the managers that have the kafka service;
- the partitions without leader: no data can be written to or read from them;
- the under replicated partitions;
- with `-l`, the lag of every consumer group.

```
# rbcli kafka status -l
Brokers
------------------------
Id    Manager      State
------------------------
1001  rbmanegron1  up
1004  rbmanegron3  up
------------------------

38 topics, 124 partitions
38 topics with one replica: a partition is lost if its broker goes away

Consumer groups
-------------------------------------------------------------------
Group                                    Partitions  Consumers  Lag
-------------------------------------------------------------------
redborder-license-consumer               10          2          12
redborder-vortex-druid-metrics-pipeline  2           2          32
...
-------------------------------------------------------------------

OK      no problems found
```

| Option | |
|---|---|
| `-l`, `--lag` | Also the lag of the consumer groups (yellow when it is over 100000) |

### Partitions in a broker that left the cluster

When a manager is retired its broker leaves the cluster, but its kafka partitions are not moved. The partitions
whose only replica was in it have no leader any more (most topics have one replica), and half of what is written to
those topics fails; if `__consumer_offsets` is affected the consumer groups can not be read (`-l`). `kafka status`
shows them:

```
Partitions without leader
------------------------------------------------------------------------------------------------------
Topic                 Partitions                  Replicas
------------------------------------------------------------------------------------------------------
__consumer_offsets    1,3,5,7,9,11,13,15... (25)  1003 (not in the cluster)
rb_bi                 1                           1003 (not in the cluster)
...
Their replicas are in brokers that left the cluster (1003): move them to the brokers of the cluster with
kafka-reassign-partitions (the data that was only in them is lost)

ERROR   62 partitions without leader (no data can be written or read in them): their replicas are in brokers that are not in the cluster (1003)
```

To fix it, in a manager (the data of those partitions was only in the retired broker: it is lost in any case):

```
rbcli cluster members kafka
```

It runs `rb_cluster_members.sh kafka` (redborder-manager 13.3.0 or later; `-y` does not ask, and
`rb_cluster_members.sh kafka -t <topic>` acts only on one topic). The plan it applies is saved in
`/var/log/kafka_reassign_retired_<date>.json`. These are the steps it does, to do them by hand with an older
redborder-manager:

1. If `kafka-reassign-partitions --bootstrap-server kafka.service:9092 --list` shows reassignments to brokers that
   are not in the cluster any more, cancel them first (`--cancel` with a json file with those partitions and their
   current replicas); `rb_reassign_partitions` does not run while there is one.
2. See what would change, and then do it. `rb_reassign_partitions` (redborder-kafka) spreads the partitions among
   the brokers of the cluster:
   ```
   rb_reassign_partitions -d     # dry run
   rb_reassign_partitions -de    # execute
   ```
3. The reassignments stay in progress: the new replicas can not copy the data from a leader that does not exist.
   Elect a leader among the replicas that are alive (the partitions start empty):
   ```
   kafka-leader-election --bootstrap-server kafka.service:9092 --election-type unclean --all-topic-partitions
   ```
4. If `kafka-reassign-partitions --list` still shows the reassignments, submit them again with `--additional`
   (same partitions and target replicas) so that the controller completes them.
5. Check that `rbcli kafka status -l` says `OK`.

## rbcli s3 status

The state of S3: `rb_seaweedfs_status.sh` (redborder-manager: this node, masters, filers, volume servers,
replication, garbage, connectivity, buckets) and a **write test**: an object is written, read and deleted in the
bucket of the managers through `s3.service`, with the credentials of the services (`passwords/s3` data bag). It
detects problems that the status of the services does not show, as volume servers without writable volumes.

```
# rbcli s3 status
SeaweedFS status in rbmanegron1 - 2026-12-23 16:50:47

This node
  seaweedfs-master                   running (since 2026-12-23 14:50:45)
  ...
Replication
  Configured replication             001 (2 copies in different managers)
  Under replicated volumes           0
  ...
OK: the SeaweedFS cluster is healthy

Write test
OK      put    0.18s
OK      get    0.18s
OK      delete 0.18s
```

The test object (`rbcli-write-test/<manager>-<time>`) is always deleted, also when a step fails. Every step has a
timeout of 30 seconds: a step that does not answer is an error.

| Option | |
|---|---|
| `-v`, `--verbose` | Also the raw output of the weed shell commands |
| `-W`, `--no-write` | Do not run the write test |

Exit code: the one of `rb_seaweedfs_status.sh` (0 OK, 1 warnings, 2 errors), or 2 if the write test fails.

## rbcli vip list

The virtual IPs of keepalived: the manager that has each one, the priority of every manager and, for the balanced
ones, the real servers of LVS (table of the manager that has the IP).

```
# rbcli vip list
----------------------------------------------------------------------------------------
Virtual IP    Manager      Priorities (keepalived)        Real servers (port: servers)
----------------------------------------------------------------------------------------
10.1.209.100  rbmanegron1  rbmanegron1=52 rbmanegron3=51  443: 10.1.209.222 10.1.209.225
----------------------------------------------------------------------------------------
OK      1 virtual IPs, no problems found
```

Problems found: a virtual IP that no manager has, a virtual IP in more than one manager at the same time (split
brain), keepalived stopped in a manager that has virtual IPs configured. The address that every real server has in
`lo` for LVS direct routing is not counted.

## rbcli hosts check

If `/etc/hosts` of the managers is up to date with `cluster_hosts.json` (`rb_update_hosts.sh --check`), and the
address that `<manager>.node` resolves to in every manager, compared with the sync address of that manager (cluster
members). A wrong `/etc/hosts` makes the services of a manager talk to the address that a manager had before.

```
# rbcli hosts check all
-----------------------------------------------------------
Manager      /etc/hosts  rbmanegron1.node  rbmanegron3.node
-----------------------------------------------------------
rbmanegron1  up to date  10.1.222.222      10.1.222.225
rbmanegron3  up to date  10.1.222.222      10.1.222.225
-----------------------------------------------------------
OK      no problems found
```

An `outdated` `/etc/hosts` is fixed running `rb_update_hosts.sh` in that manager (chef-client runs it too).

## rbcli service list

| Command | |
|---|---|
| `rbcli service list` | Services of this node: status, runtime, cgroup, memory (every kind of node) |
| `rbcli service list <manager>` | The same for another manager (its `rbcli service list`, run there) |
| `rbcli service list all` | Services of every manager, one column per manager, and the totals |

| Option | |
|---|---|
| `-q`, `--quiet` | Without runtime and memory |
| `-n`, `--no-color` | Without colors |

In `all`: `not running!!` is a service enabled but stopped, `starting`/`stopping`/`reloading` a service that is
changing (counted as "Changing" in the summary) and `unreachable` a manager that could not be checked.
`rbcli service all` does not exist any more: it is `rbcli service list all`.
