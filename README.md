# the-restore-left-things-behind

A SQL Server database restored onto **Azure SQL Managed Instance** comes up
ONLINE, with every table, user, view and CLR assembly inside it — and its
login, its SQL Agent job, its linked server, its permission to run CLR and its
cross-database view are all broken. None of those live in the database, so a
backup does not carry them. Then the same objects are scripted onto the
instance and all five work. Then each one is tried on **Azure SQL Database**,
which refuses all five, along with the restore itself.

This is the usual reason a migration lands on a managed instance rather than
SQL Database, measured rather than asserted.

## The result

One live drill, 28 November 2026, from SQL Server 2022 (a container on the
GitHub runner) to a General Purpose managed instance in Central US. Every
phase was graded against [`expectations.json`](expectations.json), written
before the first run.

| After... | login | Agent job | linked server | CLR | cross-database view |
|---|---|---|---|---|---|
| building the source | works | works | works | works | works |
| restoring AppDb | **broken** | **broken** | **broken** | **broken** | **broken** |
| restoring RefDb as well | **broken** | **broken** | **broken** | **broken** | works |
| running the instance-objects script | works | works | works | works | works |

Both restores succeeded — AppDb in 26.0 seconds, RefDb in 21.4 — and the
restored AppDb held everything that was in it on the source: 200 orders, the
`app_reporting` user, the `RegexTools` assembly, the CLR function and the
view. What failed, and why:

| Check | After the restore | Why |
|---|---|---|
| login | user present, mapped to no login (`0/0`) | A user is tied to its login by SID. The login lives in `master`, which was not restored. |
| Agent job | error 14262, job does not exist | Jobs live in `msdb`. |
| linked server | error 7202, not in `sys.servers` | Linked servers and their login mappings live in `master`. |
| CLR | error 6263, CLR is disabled | The assembly came across inside AppDb. Permission to run it — `clr enabled`, and the trusted-assembly entry `clr strict security` requires — is instance configuration. |
| cross-database view | error 208, `RefDb.dbo.Regions` invalid | The view came across; the database it reads did not, until it was restored too. |

On **Azure SQL Database** the same features were refused outright, each with
its own error:

| Probe | Refused with |
|---|---|
| `RESTORE DATABASE ... FROM URL` | 40510 — statement not supported |
| `msdb.dbo.sp_add_job` | 40515 — reference to database name not supported |
| `sp_addlinkedserver` | 2812 — stored procedure does not exist |
| `CREATE ASSEMBLY` | 10341 — user-defined assemblies not supported |
| `SELECT ... FROM RefDb.dbo.Regions` | 40515 — reference to database name not supported |

## What the run showed that the prediction did not

**The managed instance's restore said nothing.** On SQL Server, `RESTORE`
reports `RESTORE DATABASE successfully processed 466 pages`. The managed
instance's `RESTORE ... FROM URL` returned with no informational message at
all. The drill never trusted that message — a restore counts as done only when
`sys.databases` shows the database ONLINE — so nothing depended on it, but a
script that waits for the familiar line would wait forever.

**The SQL Database refusals are not all the same kind.** Three are the
service saying it does not support something (40510, 10341, and 40515 for
three-part names). The linked server is refused as `2812`, *could not find
stored procedure* — the procedure simply does not exist there. A migration
assessment that matches on "not supported" messages would miss it.

**Restoring a second database repaired the first.** The cross-database view
broke on the AppDb restore and started working, with no change to AppDb, the
moment RefDb was restored beside it. Databases that reference each other have
to move as a set, and the managed instance is where that set can land.

## The problem

A database backup contains a database. A SQL Server *instance* holds a good
deal more that applications depend on, in places a backup never reads:
logins in `master`, jobs in `msdb`, linked servers and their stored
credentials, and configuration such as `clr enabled`. A restore that
completes cleanly, onto a target that accepts every byte, can still leave the
application unable to sign in, its nightly job never running, and its
reporting queries failing.

Azure SQL Managed Instance is built to take those instance-level pieces;
Azure SQL Database is not. That difference is usually given as a bullet in a
comparison table. This lab runs it.

## How it measures

- **The source estate** is built on a SQL Server 2022 container on the runner:
  `AppDb` and `RefDb`; a SQL login with a fixed SID and `VIEW SERVER STATE`; a
  SAFE CLR assembly (`RegexTools`, a regular-expression function — the
  classic reason a database carries one) trusted by SHA-512; a linked server
  that loops back to the instance and signs in as that login; and an Agent job
  that writes a row. Every check must work on the source, or the drill is
  graded **Unknown** — a "broken" result only means something if the same
  check worked before the move.
- **The move** is a native backup to Blob Storage and `RESTORE ... FROM URL`
  on the instance, through a user delegation SAS minted for the run and
  expiring in two hours. Shared keys are disabled on the storage account, so
  no other kind of SAS can exist.
- **The checks** each run one query and compare one value. A check works only
  if the query raised no error *and* returned what was expected: an orphaned
  user is not an error, it is `0/0` where `1/1` should be. The Agent check
  starts the job and waits for its row; a job that "succeeds" without writing
  anything has not been shown to work.
- **The repair** is the same instance-objects script that built the source,
  pointed at the instance — a new password for the login, the same SID, so the
  restored user maps to it again.
- **The refusals** run on a Basic Azure SQL Database. A control query on the
  same connection must succeed and report engine edition 5 (SQL Database)
  first; otherwise a "refused" probe could just be a broken connection, and
  the result is Unknown.

The instance is **kept between drills**, so the drill also has to prove it
starts clean. It drops everything the lab creates, then inventories the
instance — databases, jobs, linked servers, logins, trusted assemblies,
`clr enabled` — and refuses to grade a run if anything is left.

## Predicted, then tested for free

The grading lives in [`module/RestoreAudit`](module/RestoreAudit) and is covered by 50
Pester tests in CI, including every way a phase can be Unknown rather than passed.
CI then runs the **whole drill between two SQL Server containers** on every
push: build the estate, back up to disk, restore on the second container,
grade against the same `expectations.json`. A plain SQL Server restore leaves
the same things behind as a managed instance restore, so a broken script or a
wrong prediction fails there, before any Azure run.

## Running it

One-time setup, as an Owner of the subscription: run `bootstrap/` with
Terraform. It creates the resource groups, the Terraform state account, the
backup account with a one-day lifecycle rule, and an app registration
federated to this repository's `lab` environment, with:

- **Contributor** on `rg-sqlmi-lab` only;
- **Storage Blob Data Contributor** on its own state container, and on the
  backup account (minting a user delegation key is an account-level action).

Set `AZURE_CLIENT_ID`, `AZURE_TENANT_ID` and `AZURE_SUBSCRIPTION_ID` as
secrets on the `lab` environment, and `TFSTATE_ACCOUNT`, `BACKUP_ACCOUNT` and
`DEPLOYER_NAME` as variables. There are no stored credentials.

Then, from the Actions tab:

- **Build** — once. Network, comparison server, and the managed instance on
  the free offer. It removes the default 9-to-5 schedule and leaves the
  instance stopped. Re-running it only re-checks.
- **Drill** — starts the instance, runs everything above, uploads the evidence,
  then empties the instance, deletes the backups, closes access, drops the
  comparison database and stops the instance whether or not anything failed.
  The last step asks Azure, not Terraform, whether all of that happened.
- **Keep stopped** — nightly. Closes anything a cancelled drill left open and
  stops the instance.

## Cost

| | |
|---|---|
| Managed instance | **$0.** Microsoft's free offer: one General Purpose instance per subscription, 720 vCore-hours a month for twelve months, 64 GB, licence and backups included. When the hours run out it stops; it does not bill. A drill uses one or two started hours of a 4-vCore instance — 4 to 8 of the 720. |
| Kept between drills | Stopped, a managed instance normally still bills storage and backups. On the free offer both are included. |
| Comparison database | Basic, about **$0.007 an hour**, created at the start of a drill and deleted at the end. |
| Storage and network | Under a cent: Terraform state, backups that live for minutes, and a VNet, NSG and route table that are not billed. |

**Measured, from Cost Management:** the build and both drills on 28 November
billed **$0.0203** — $0.0201 of it the comparison database. The managed
instance billed nothing that day: there is no Managed Instance line at all.
On 29 November, a full day with the instance kept stopped, the lab's resource
group billed **$0.00**.

**The one way this could cost real money** is an instance created without the
free offer: about $0.61 an hour for compute alone. The build passes
`--pricing-model Freemium`, reads the pricing model back the moment the
instance exists and deletes it if it is anything else; every start and stop
checks it again, and so does the final check of every drill.

## How it got here

- **The first build failed before creating the instance.** This subscription
  is refused new Azure SQL servers in East US 2 (`ProvisioningDisabled`) and
  accepted in Central US, so the lab moved there. The first instance then
  built in about twelve minutes, against Microsoft's guidance of up to several
  hours.
- **The first drill failed after starting the instance.** Starting a stopped
  instance took 1,208 seconds — longer than the GitHub OIDC token exchanged at
  the start of the job stays valid — so minting the backup SAS failed with
  `AADSTS700024`. Its clean-up had already been written to sign in again
  first, and left everything stopped and closed. The drill now signs in again
  after the start.
- **The second drill** is the run reported above. The restore phase recorded
  success as the matching state string rather than `true` because of how a
  helper returned its rows; the grade was unaffected and the helper has since
  been fixed.

## What this does not show

- **One small estate, one run.** Two databases, one of each object. A real
  instance has many more kinds of instance-level object — server audits,
  credentials, Database Mail, server triggers, endpoints — and each needs the
  same treatment.
- **Not every repair is a script.** Some instance features do not exist on a
  managed instance at all; this lab chose five that do.
- **Not the only migration path.** The Managed Instance link and Azure
  Database Migration Service move databases continuously and with less
  downtime. They move *databases* too, and leave the same things behind.
- **SQL Database has its own answers** to some of these — elastic jobs,
  elastic query — which are different features, not the same ones refused.
