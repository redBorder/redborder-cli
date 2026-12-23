# redborder-cli

This is the CLI for the Redborder platform, a powerful tool for managing and executing tasks across nodes in a distributed system.

# BUILDING

- Build rpm package for redborder platform:
1. Clone the repository:
```bash
git clone https://github.com/redborder/redborder-cli.git
```
2. Navigate into the cloned directory:
```bash
cd redborder-cli
```
3. Build the project using the provided Makefile:
```bash
sudo make
```
Find the built RPM packages under:
```bash
packaging/rpm/pkgs/
```

# RUNNING RBCLI

## Print helper
To get a list of available commands and options, use:
```bash
rbcli help
```

## Get all nodes list
```bash
rbcli node list
```

## Execute command in one node
```bash
rbcli node execute <node_name> '<command>'
```

## Execute command in all nodes
To execute a command on all nodes in the list use:
```bash
rbcli node execute all '<command>'
```

For example:
```bash
rbcli node execute all 'echo\ H3110_w0r1d'
```
Notice the command needs to have special characters escaped, like white spaces, dashes or quotes.

## Update the node to another release
Looks for the releases available at https://packages.redborder.com/releases, compares them with the installed
`redborder-repo-<version>` package and lets you choose the version to update to:
```bash
rbcli update
```
The special `latest` and `testing` repos are offered too. Other options:
```bash
rbcli update --list                            # only show the available versions
rbcli update --release 26.06.21 --yes          # unattended update
rbcli update --mirror packages-sc.redborder.com  # use a mirror of the packages host
```
If the installed repo already points to a mirror, that mirror is used by default.

## Services of the nodes
```bash
rbcli service list                # services of this node
rbcli service list <manager>      # services of another manager
rbcli service list all            # services of every manager, one column per manager
```

## Status of the cluster of managers
Every command, its output and how to fix what it finds: [docs/cluster_commands.md](docs/cluster_commands.md).
Only in the managers. The commands that take `<node>|all` check this node without it. They exit with 1
when they find a problem, so they can be used in scripts.
```bash
rbcli cluster status [-x]         # serf, member id, sync IP, chef server role, last chef run, topology (-x: versions)
rbcli cluster versions [-d]       # redborder packages and cookbooks of every manager (-d: only the different ones)
rbcli cluster members             # members of the cluster (cluster_members data bag)
rbcli cluster members retire <manager> [-y]
rbcli cluster members kafka [-y]        # move the kafka partitions of retired managers to the brokers of the cluster
rbcli chef status [<node>|all] [-r N]   # last chef-client runs, and if one is running
rbcli chef run [<node>|all] [-w]        # start a chef-client run (-w: wait and show the result)
rbcli zookeeper status [<node>|all]     # without node, zkServer.sh status; with all, the ensemble
rbcli kafka status [-l]           # brokers, partitions without leader or under replicated (-l: consumer lag)
rbcli s3 status [-W]              # SeaweedFS cluster and a write test in the bucket (-W: no write test)
rbcli vip list                    # virtual IPs: manager that has each one, keepalived priorities, real servers
rbcli hosts check [<node>|all]    # /etc/hosts up to date and what <manager>.node resolves to
```
