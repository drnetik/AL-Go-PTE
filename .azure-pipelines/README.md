# Two-step release with Azure DevOps

GitHub builds the release with AL-Go; Azure DevOps (ADO) installs it in Business Central
online: first in the acceptance environment, then, after the customer's sign-off, in
production. Each customer has a pipeline of its own.

| File | Purpose | Maintained in |
|---|---|---|
| [two-step-release.yml](two-step-release.yml) | The flow, shared by all customers | AL-Go template |
| [Deploy-Release.ps1](Deploy-Release.ps1) | Installs the apps | AL-Go template |
| `README.md` | This guide | AL-Go template |
| `<project>/.azure-pipelines/release.yml` | One customer: environments, tenant, projects | Your repository |

*Update AL-Go System Files* overwrites the template's files: change them there, and document
your own setup elsewhere.

## Set up

### 1. App registration

Once per app registration; a multitenant one can serve several customers.

1. In Microsoft Entra, give it the application permission *Dynamics 365 Business Central >
   `AdminCenter.ReadWrite.All`* and create a client secret.
2. In **each** customer's Business Central admin center, add its client ID under *Authorized
   Microsoft Entra apps* and grant consent.

Details: [authenticate with Microsoft Entra apps](https://learn.microsoft.com/dynamics365/business-central/dev-itpro/administration/administration-center-api#authenticate-by-using-service-to-service-microsoft-entra-apps).

### 2. Variable group

Under *Pipelines > Library*, create the group `bc-deploy` with the secret variable
`AuthContext`, in AL-Go's format:

```json
{"ClientID":"<client ID>","ClientSecret":"<client secret>"}
```

A `TenantID` in it is ignored, `tenantId` of the pipeline counts. A refresh token or a
context without a secret is not supported. A customer with an app registration of its own
gets its own group, named in `variableGroup`.

### 3. GitHub connection

Under *Project settings > Service connections*, create a GitHub connection that can read the
repository's releases.

### 4. Environments and sign-off

Create both environments under *Pipelines > Environments* **before the first run**: a run
creates a missing one without any checks and installs straight away.

The name is `<Business Central environment>-<customer>`, e.g. `UAT-CONTOSO`: the part before
the first `-` must be the name of the environment in Business Central.

Set on production, under *Approvals and checks*:

- **Approvals**: who signs off. The request goes out once acceptance is installed. List only
  the people whose sign-off counts, or require all approvers: with a minimum of one, any
  approver releases the installation. A sign-off that times out skips production.
- **Business Hours**: days, time window and time zone in which the installation may start. A
  sign-off outside the window waits for the next one.

### 5. Customer pipeline

Add `.azure-pipelines/release.yml` to the customer's AL-Go project folder:

```yaml
trigger: none
pr: none

parameters:
  - name: version
    displayName: Release tag, e.g. 1.0.42
    type: string

extends:
  template: /.azure-pipelines/two-step-release.yml # from the repository root
  parameters:
    version: ${{ parameters.version }}
    acceptanceEnvironment: UAT-CONTOSO
    productionEnvironment: PROD-CONTOSO
    githubConnection: <service connection>
    tenantId: <customer's Microsoft Entra tenant ID>
    projects:
      - <AL-Go project>
```

| Parameter | Default | Meaning |
|---|---|---|
| `version` | | Tag of the GitHub release |
| `acceptanceEnvironment` | | Name of the ADO environment of the first step |
| `productionEnvironment` | none | Name of the ADO environment of the second step; without it the flow ends after acceptance |
| `githubConnection` | | Service connection that reads the release |
| `tenantId` | | Customer's tenant |
| `variableGroup` | `bc-deploy` | Variable group with `AuthContext` |
| `projects` | | AL-Go projects whose apps are installed, named as in the release's zip files |
| `excludeAppIds` | none | IDs of apps that are left out |
| `upgradeDependencies` | `true` | `false` installs missing dependencies but leaves older ones as they are |
| `forceSync` | `false` | `true` applies destructive schema changes, in production too: data in removed fields is lost |

Push the file, then create a pipeline from it under *Pipelines > New pipeline > GitHub >
Existing Azure Pipelines YAML file*. Give it access to its environments, its variable group
and the GitHub connection.

## Release

1. Create a release from `main` in GitHub.
2. Run the customer's pipeline with the release tag.
3. The customer tests in acceptance and signs off in ADO.
4. Production gets the very files that were installed in acceptance.

## How apps are installed

Through the Business Central Admin Center API, dependencies first, one app at a time. Apps
that are up to date are skipped, newer ones are never downgraded. The first failure stops the
run; it can be started again. Older app versions are not unpublished.

To see what would be installed, put the release's zip files, unextracted, in a folder, set
`BC_AUTHCONTEXT` to the `AuthContext` JSON and run the script with `-WhatIf`:

```powershell
./.azure-pipelines/Deploy-Release.ps1 -ReleaseFolder <folder> -TenantId <tenant ID> -Environment UAT -Projects <project> -WhatIf
```

## Troubleshooting

| Message | Cause |
|---|---|
| `AuthContext is not set.` | The variable group has no `AuthContext` |
| `Variable group was not found or is not authorized for use` | Wrong `variableGroup`, or the pipeline has no access to it |
| `Not version … of main` | The release was not built from `main`, or the tag does not match its files |
| `Expected one Apps zip of '…', found 0.` | Name in `projects` does not match the release's zip files |
| 401 or 403 from Business Central | App registration not authorized in the customer's admin center, or consent missing |

## Provide it through an AL-Go template

Put the three shared files in `.azure-pipelines` of the custom template repository and list
them in its `.github/AL-Go-Settings.json`:

```json
"customALGoFiles": {
  "filesToInclude": [
    { "sourceFolder": ".azure-pipelines", "filter": "two-step-release.yml" },
    { "sourceFolder": ".azure-pipelines", "filter": "Deploy-Release.ps1" },
    { "sourceFolder": ".azure-pipelines", "filter": "README.md" }
  ]
}
```

A repository gets them with its second *Update AL-Go System Files*: the first one brings the
setting. Keep them free of customer and repository specifics.
