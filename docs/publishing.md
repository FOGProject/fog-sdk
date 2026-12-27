# Publishing

CI builds and checks the files. A GitHub release publishes the packages to all
three registries, after a reviewer approves. A person publishes the first
version on npm.

**A published version number can never be used again**, on any of the three
registries. This is also true after you delete, unlist or yank it. To fix a bad
release, publish a new version.

## The files

| Client | Registry | File |
|---|---|---|
| `FogSdk` | PowerShell Gallery | `FogSdk.<version>.nupkg` |
| `FogSdk.V2` | PowerShell Gallery | `FogSdk.V2.<version>.nupkg` |
| `fogsdk` | PyPI | `fogsdk-<version>-py3-none-any.whl`, `fogsdk-<version>.tar.gz` |
| `fogsdk-v2` | PyPI | `fogsdk_v2-<version>-py3-none-any.whl`, `fogsdk_v2-<version>.tar.gz` |
| `@fogproject/sdk` | npm | `fogproject-sdk-<version>.tgz` |

Publish the files that CI built and checked. Take them from the run of the
commit that you release
([`gh run download`](https://cli.github.com/manual/gh_run_download)):

```sh
gh run download <run-id> -R FOGProject/fog-sdk -n packages -D dist
python3 ci/check-packages.py dist
```

To build one locally, run `./make.sh --client <name> --target Package`. The
names are `pwsh`, `python`, `pwsh-v2`, `python-v2` and `typescript`.

Before you release:

- Merge `dev` to `main` first. The links in the packages point to `main`.
  Until then, a link to a new file does not open.
- Check that the changelog of the client has the version and no
  "not published yet".
- Each version is in one place:
  `spec/generators/autorest-readme.md` (`module-version`),
  `spec/generators/openapi-generator-config.json` (`packageVersion`),
  `spec/generators/v2/emit-ps.mjs` (`VERSION`, `PRERELEASE`),
  `python-v2/src/fogsdk_v2/_version.py`, and `typescript/package.json`.
  For `FogSdk.V2`, run the generator again after a change.

## Release

A release publishes each package whose version its registry does not have. A
version that is there already is skipped, so change the version of each package
that you want to ship.

1. Merge `dev` to `main` with a merge commit, when `ci` of that pull request is
   green. `ci` does not run again on `main`: the workflows publish the packages
   that the pull request built. If `main` has a change that `dev` does not have,
   they stop. Then select **Run workflow** on `main` in
   [ci](https://github.com/FOGProject/fog-sdk/actions/workflows/ci.yml) first.
2. Create the release on that commit. The tag is `release-` and the date, because
   each package has its own version. The environments accept only a tag with that
   start, or `main`.

   ```sh
   gh release create release-2026.12.24 -R FOGProject/fog-sdk --target <commit> --generate-notes
   ```

3. `publish to PyPI`, `publish to npm` and `publish to PowerShell Gallery`
   start. Each shows the hashes of its files, then waits for a reviewer:
   **Review deployments**, select the environment, **Approve and deploy**. Before you approve, check that the commit
   is on `main`. A tag can point to any commit, and the workflow comes from the
   tag. This command must answer `behind` or `identical`:

   ```sh
   gh api repos/FOGProject/fog-sdk/compare/main...<commit> --jq .status
   ```

If a run fails, correct the cause and run it again. To
publish without a release, use **Run workflow** on `main`.

## PowerShell Gallery

1. **Account and key.** The Gallery has no Trusted Publishing
   ([request](https://github.com/PowerShell/PowerShellGallery/issues/353)), so
   the workflow uses an API key. Create a
   [PowerShell Gallery account](https://learn.microsoft.com/en-us/powershell/gallery/how-to/publishing-packages/publishing-a-package).
   Then create an
   [API key](https://learn.microsoft.com/en-us/powershell/gallery/how-to/managing-profile/creating-apikeys)
   with the permission "Push new or update packages" and the glob
   pattern `FogSdk*`. Store it in the GitHub environment `powershell-gallery`.
   This command asks for the key, so it does not enter your history:

   ```sh
   gh secret set PSGALLERY_API_KEY -R FOGProject/fog-sdk --env powershell-gallery
   ```

   A key lasts 365 days at most. The Gallery sends an e-mail 10 days before it
   expires. Then create a new key and run the command again.
2. **Publish.** Create a [release](#release). For one package without a release,
   open
   [publish to PowerShell Gallery](https://github.com/FOGProject/fog-sdk/actions/workflows/publish-psgallery.yml),
   select **Run workflow** on `main`, and choose the package.

   The workflow skips a package while its changelog says "not published yet".
   `FogSdk.V2` says so until API v2 is frozen. If a push fails, use **Re-run all
   jobs**: it asks the Gallery again which versions it has.
3. **Check.**

   ```powershell
   Find-PSResource -Name FogSdk -Repository PSGallery
   Find-PSResource -Name FogSdk.V2 -Prerelease -Repository PSGallery
   ```

4. **Undo.** You cannot delete a package.
   [Unlist it](https://learn.microsoft.com/en-us/powershell/gallery/how-to/publishing-packages/unlisting-packages):
   open the package page, select **Delete Module**, clear **Listed**, and save.
   A user who names the version can still install it. For sensitive data or
   harmful content, use **Contact Support** on the package page.

## PyPI

1. **Account.** Create a PyPI account, confirm the e-mail address, and set up
   two-factor authentication. There is no token: PyPI trusts one workflow of
   this repository
   ([Trusted Publishing](https://docs.pypi.org/trusted-publishers/)).

   Before the first upload, open <https://pypi.org/manage/account/publishing/>
   and add a pending publisher on the GitHub tab, one for each package:

   | Field | `fogsdk` | `fogsdk-v2` |
   |---|---|---|
   | PyPI Project Name | `fogsdk` | `fogsdk-v2` |
   | Owner | `FOGProject` | `FOGProject` |
   | Repository name | `fog-sdk` | `fog-sdk` |
   | Workflow name | `publish-pypi.yml` | `publish-pypi.yml` |
   | Environment name | `pypi-fogsdk` | `pypi-fogsdk-v2` |

   A pending publisher does not reserve the name. The first upload does.
2. **Publish.** Create a [release](#release). For one package without a release,
   open
   [publish to PyPI](https://github.com/FOGProject/fog-sdk/actions/workflows/publish-pypi.yml),
   select **Run workflow** on `main`, and choose the package.
3. **Check** <https://pypi.org/project/fogsdk/> and
   <https://pypi.org/project/fogsdk-v2/>. Then install into an empty
   environment:

   ```sh
   python3 -m venv venv && venv/bin/pip install fogsdk==0.2.0 fogsdk-v2==0.1.0a1
   ```

   `fogsdk-v2` has no stable version yet. While that is so,
   `pip install fogsdk-v2` also installs the preview, without `--pre`. The
   [version rules](https://packaging.python.org/en/latest/specifications/version-specifiers/#handling-of-pre-releases)
   say that an installer takes a pre-release when no other version satisfies
   the request. Nothing to do here: the preview warning at import tells the
   user. To stop it for a while, yank the version.

4. **Undo.** [Yank the release](https://docs.pypi.org/project-management/yanking/):
   open `https://pypi.org/manage/project/<name>/releases/`, select **Options**,
   then **Yank**, and give a reason. An installer then ignores it, unless a user
   asks for that exact version. A file name can
   [never be used again](https://docs.pypi.org/publishing/troubleshooting/#why-am-i-getting-a-filename-or-contents-already-exists-or-filename-has-been-previously-used-error),
   also after you delete the project.

## npm

1. **Account and organization.** Create an npm user account and set up
   two-factor authentication. The scope `@fogproject` needs an
   [organization](https://docs.npmjs.com/creating-an-organization) named
   `fogproject` (the free plan for public packages).
2. **Publish the first version** by hand. npm trusts a workflow only for a
   package that [exists](https://docs.npmjs.com/cli/v11/commands/npm-trust).
   Publish the tarball
   ([scoped public packages](https://docs.npmjs.com/creating-and-publishing-scoped-public-packages),
   [`npm publish`](https://docs.npmjs.com/cli/v11/commands/npm-publish)). npm
   asks for the second factor.

   ```sh
   npm login
   npm publish ./dist/fogproject-sdk-0.1.0-preview.1.tgz --access public --tag preview
   ```

3. **Check.**

   ```sh
   npm view @fogproject/sdk dist-tags versions
   ```

   After the first publish, `latest` can show the preview version too, next to
   `preview`. Then `npm install @fogproject/sdk` installs the preview.
   The [npm documentation](https://docs.npmjs.com/cli/v11/commands/npm-dist-tag)
   says that `--tag` does not set `latest`, and says nothing about the first
   publish of a package. One example in the registry has both tags with one
   preview version: `npm view @obsidianguard/sdk dist-tags`.

   Nothing to do at the first publish. The workflow gives a stable version the
   tag `latest`, and a version with a hyphen the tag `preview`.

4. **Trust the workflow**, one time, after the first version. There is no token
   ([Trusted Publishing](https://docs.npmjs.com/trusted-publishers)). On
   npmjs.com, open the settings of the package, then **Trusted Publisher**, then
   **GitHub Actions**:

   | Field | Value |
   |---|---|
   | Organization or user | `FOGProject` |
   | Repository | `fog-sdk` |
   | Workflow filename | `publish-npm.yml` |
   | Environment name | `npm-sdk` |
   | Allowed actions | also allow `npm publish` |

   npm allows only `npm stage publish` by default. The workflow uses
   `npm publish`, because the reviewer on GitHub approves it. The entry
   expires when no publish succeeds in 2 days. Then delete it and create it
   again. So add it just before a release that has a new version of this package.
   Then, in **Publishing access**, select **Require two-factor authentication
   and disallow tokens**.
5. **Publish a later version.** Create a [release](#release), or use
   **Run workflow** on `main` in
   [publish to npm](https://github.com/FOGProject/fog-sdk/actions/workflows/publish-npm.yml).
6. **Undo.** Mark the version as
   [deprecated](https://docs.npmjs.com/cli/v11/commands/npm-deprecate):

   ```sh
   npm deprecate @fogproject/sdk@0.1.0-preview.1 "Do not use. <reason>"
   ```

   [Unpublishing](https://docs.npmjs.com/policies/unpublish) is possible in the
   first 72 hours when no other package depends on it, and later only under
   further conditions. You cannot undo an unpublish.
