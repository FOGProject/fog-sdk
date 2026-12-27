# fog-sdk

> see https://aka.ms/autorest

Run this with `Invoke-FogApiGeneration.ps1`, which pins the generator versions.
Invoking `autorest` directly against this file works, but pins nothing -- and the
generated surface is not committed, so an unpinned run is the one thing that can
change the shipped module without changing a tracked file.

``` yaml
# The 3.0 form of the pinned v1 document (spec/openapi/fog-v1.json is 3.1,
# which AutoRest cannot read). `make.ps1 -Target Document` writes it, from the
# commit in spec/openapi/PROVENANCE.json. Relative to this file.
#
# Its operationIds must carry the underscore that FOGProject/fogproject#1373
# added: every generator splits operationId on `_` to find the verb.
# Invoke-FogApiGeneration.ps1 checks this before the run.
input-file: ../build/fog-v1-oas30.json

module-name: FogSdk
namespace: FogSdk

# The version of the module is its own, not the one of FOG. This is the one
# place that holds it.
module-version: 0.3.0

# The online help link of a cmdlet is this text, then fogsdk/<cmdlet>. No
# online page for one cmdlet exists, so the `#` makes each link open the
# package page. The default points to a page of Microsoft that does not exist.
help-link-prefix: https://github.com/FOGProject/fog-sdk/blob/main/pwsh/PACKAGE.md#

# What the manifest and the gallery show. No single quotes: the generator puts
# each value between single quotes.
metadata:
  authors: FOG Project
  owners: FOG Project
  companyName: FOG Project
  copyright: (c) 2026 FOG Project. MIT License.
  description: PowerShell client for the FOG Project API v1, one cmdlet for each operation, with a credential store.
  licenseUri: https://github.com/FOGProject/fog-sdk/blob/main/LICENSE
  projectUri: https://github.com/FOGProject/fog-sdk
  tags: FOG FOGProject imaging

# The `Fg` in Get-FgHost. class.js composes the noun as
# prefix + subjectPrefix + subject -- the same knob that puts the `Az` in
# Get-AzVirtualMachine and the `Mg` in Get-MgUser. Without it this module
# exports Get-Host, which collides with the PowerShell built-in.
#
# `Fg`, NOT `Fog`, and this is load-bearing. FogApi exports Get-FogHost and
# users write their own. Two modules cannot both export one name, and
# DefaultCommandPrefix does NOT rename binary cmdlets -- measured at 0 of 164
# across four configurations -- so a collision cannot be resolved at import
# time. This prefix is the only defence and it is fixed here, at generation.
#
# Changing it later means regenerating AND breaking every script that used the
# old names. Decide once.
prefix: Fg

verb-mapping:
  # Not in the built-in table, so Host_Count would land in the
  # guess-a-verb path. It cannot map to Get: the subject would be Host and
  # it would collide with Host_Get. Measure is the approved verb for
  # "how many".
  Count: Measure

  # The module has always used Find-, and its docs and aliases say so.
  Search: Find

directive:
  # AutoRest rewrites Update to Set for a PUT, hardcoded after the verb
  # map (create-commands-v2: `wait! "update" should be "set" if it's a
  # PUT`), so verb-mapping cannot reach it. That is the Az house style;
  # this module uses Update-.
  - where:
      verb: Set
    set:
      verb: Update

  # The two multipart/form-data routes are dropped because AutoRest cannot
  # generate compilable code for multipart at all. This is not FOG's
  # document being wrong, and it is not fixable upstream: a minimal probe
  # -- one object with a single `file` property, type string, format binary
  # -- fails identically with 6 CS0411 errors, `Extensions.AddIf<T>` and
  # `Enumerable.Select` unable to infer their type arguments. An array of
  # files fails the same way.
  #
  # pwsh/PACKAGE.md says how a script calls a route that has no command.
  # Delete this directive and regenerate if a later @autorest/powershell
  # learns multipart.
  - remove-operation: Snapin_CreateWithFile
  - remove-operation: Storagegroup_UploadSnapinFile

  # The agent downloads its payload with this route and its own credential.
  # AutoRest writes C# that does not compile for its binary answer.
  - remove-operation: System_Agentpayload

  # Answers the list of files as JSON, or one file as binary. AutoRest names both
  # answers onOk and the C# does not compile. So the command gives the list, and
  # pwsh/PACKAGE.md says how a script gets a file.
  - from: openapi-document
    where: $.paths['/imagetransfer/firmware'].get
    transform: >-
      delete $.responses['200'].content['application/octet-stream'];
      $.parameters = ($.parameters || []).filter(one => one.name !== 'file');
      return $;

  # Two verbs on one route with inline bodies become one cmdlet with two
  # types for -Body, and Export-ProxyCmdlet stops. Keep one verb of each.
  - remove-operation: System_ReplacePref
  - remove-operation: Webhook_Update

  # The calls of an earlier client keep working. FOG gives the body of
  # POST /host/{id}/task a schema of its own, and marks more fields as required.
  # Neither changes the wire. So -Body stays TaskRequest, with the added field,
  # and the five fields stay optional: the server decides. The Python client does
  # the same in python/builders/v1compat.py.
  - from: openapi-document
    where: $.components.schemas
    transform: >-
      const optional = { Filedeletequeue: 'stateID', Image: 'imagePartitionTypeID',
        Multicastsession: 'storagegroupID', Snapintask: 'stateID', Storagenode: 'storagegroupID' };
      for (const name of Object.keys(optional)) {
        if ($[name] && $[name].required) {
          $[name].required = $[name].required.filter((f) => f !== optional[name]);
          if (!$[name].required.length) { delete $[name].required; }
        }
      }
      if ($.HostTaskRequest) {
        for (const field of Object.keys($.HostTaskRequest.properties)) {
          if (!$.TaskRequest.properties[field]) { $.TaskRequest.properties[field] = $.HostTaskRequest.properties[field]; }
        }
        delete $.HostTaskRequest;
      }
      return $;
  # FOG stores 0, 1 or 2 in these. It answers true or false for 0 and 1, and the
  # number 2, but the document says boolean. The module then shows an empty value.
  # Without a type it shows what FOG sent. The bodies of an update keep the
  # boolean, so -Diskselect stays a switch. See Named in FogBody.cs.
  - from: openapi-document
    where: $.components.schemas
    transform: >-
      for (const [name, field] of [['Task', 'diskselect'], ['Imageassociation', 'newest']]) {
        if ($[name] && $[name].properties[field]) { delete $[name].properties[field].type; }
      }
      return $;
  - from: openapi-document
    where: $.paths["/host/{id}/task"].post.requestBody.content["application/json"]
    transform: >-
      if ($.schema.$ref === '#/components/schemas/HostTaskRequest') { $.schema = { $ref: '#/components/schemas/TaskRequest' }; }
      return $;

  # Error is a deprecated alias of Problem that nothing refers to. Its class
  # cannot hold the property `error`, which has the class's own name.
  - from: openapi-document
    where: $.components.schemas
    transform: delete $.Error; return $;

  # PUT /group/join and POST /group/join are different operations sharing a
  # route: the PUT applies one group's fields to a list of ids, the POST
  # resolves names and creates what is missing. Both parse as group "Group"
  # + action "Join", so AutoRest merges them into a single Join-FogGroup
  # with two variants -- and then Export-ProxyCmdlet refuses it, because
  # the merged -Body parameter has two different types:
  #
  #   The parameter 'Body' has multiple parameter types [...] which is not
  #   supported.
  #
  # Naming the two bodies upstream does not fix this. Two named types are
  # still two types on one parameter. They have to be two cmdlets, so the
  # POST is renamed to its own subject.
  - rename-operation:
      from: Group_JoinByName
      to: GroupByName_Join

  # Same class of collision, for the same reason. `task` is one of
  # Route::$validTaskingClasses, so POST /task/{id}/task exists alongside
  # POST /task. Their operationIds are Task_CreateTask and Task_Create;
  # AutoRest reads the verb off the front of the action and composes the
  # noun from the group plus what is left, so both land on New-FogTask once
  # the repeated "Task" is folded away.
  #
  # Export-ProxyCmdlet then refuses the merge, because three parameters end
  # up with two types each: -Body (ITask vs the queued-task body),
  # -Shutdown (IAny vs string) and -Wol (IAny vs int). The IAny pair comes
  # from the queued-task body declaring those fields as a oneOf.
  #
  # Renaming the group gives the queueing route a noun of its own and
  # leaves New-FogTask meaning what it says: create a task record.
  - rename-operation:
      from: Task_CreateTask
      to: TaskQueue_Create

  # FOG's TaskRequest carries a `debug` field, which AutoRest expands into a
  # -Debug parameter on the eight *Task cmdlets. That collides with
  # PowerShell's common -Debug, and the collision is not cosmetic:
  #
  #   Get-Help New-FgHostTask     -> "A parameter with the name 'Debug' was
  #                                   defined multiple times for the command."
  #   (Get-Command New-FgHostTask).Parameters -> $null
  #
  # So parameter discovery and tab completion are broken for exactly the
  # cmdlets that start imaging tasks, and the Help stage fails for the whole
  # module because generate-help.ps1 calls Get-Help across the surface.
  #
  # Renamed on the cmdlet surface only. The document is NOT changed: `debug`
  # is FOG's field name, it is a reasonable one, and the request body still
  # sends `debug` on the wire. This is a client-side collision with a
  # PowerShell reserved name, so it is fixed on the client.
  - where:
      parameter-name: Debug
    set:
      parameter-name: DebugMode

  # The shared TaskRequest above has `generation`, but only a host takes it. FOG
  # answers 400 to any other task start that has it, and starts nothing.
  - where:
      verb: New
      subject: ^(?!Host)\w*Task(Queue)?$
      parameter-name: Generation
    hide: true

  # firmwarePolicy is an enum that holds the empty string ("use the server
  # setting"). AutoRest cannot derive a member name from '' and stops with
  # Prenamer/NameEmpty, so every value is named here.
  - from: openapi-document
    where: $.components.schemas.Hardwaremodel.properties.firmwarePolicy
    transform: >-
      $['x-ms-enum'] = { name: 'FirmwarePolicy', modelAsString: true, values: [
      { value: '', name: 'UseSetting' }, { value: 'off', name: 'Off' },
      { value: 'required', name: 'Required' }, { value: 'none', name: 'None' } ] };
      return $;
  # AutoRest writes no body at all for a form, and the command stops with a null
  # reference. So these two routes get a JSON body here, and the step in
  # src/custom/ModuleCustom.cs sends it as the form that the route takes.
  # A transform of the parent, or one with no copy, makes a request with no method,
  # and one `where` for both paths finds nothing. AutoRest runs a transform twice.
  - from: openapi-document
    where: $.paths['/oauth/token'].post.requestBody.content
    transform: >-
      const form = $['application/x-www-form-urlencoded'];
      return form ? { 'application/json': JSON.parse(JSON.stringify(form)) } : $;
  - from: openapi-document
    where: $.paths['/unisearch'].post.requestBody.content
    transform: >-
      const form = $['application/x-www-form-urlencoded'];
      return form ? { 'application/json': JSON.parse(JSON.stringify(form)) } : $;
  # PATCH and PUT of one path become one Update command with two parameter sets
  # that have the same parameters. PowerShell cannot choose one, so -Body was an
  # error every time. FOG gives both the same parameters, body and effect, and
  # names PATCH as the verb to use. It is also the one that Update already sent.
  - from: openapi-document
    where: $.paths
    transform: >-
      for (const path of Object.values($)) {
        if (!path.patch || !path.put) { continue; }
        const same = field => JSON.stringify(path.patch[field]) === JSON.stringify(path.put[field]);
        if (!same('parameters') || !same('requestBody')) { throw new Error('PUT is not the same as PATCH.'); }
        delete path.put;
      }
      return $;

  - from: openapi-document
    where: $.components.schemas.HardwaremodelUpdate.properties.firmwarePolicy
    transform: >-
      $['x-ms-enum'] = { name: 'FirmwarePolicy', modelAsString: true, values: [
      { value: '', name: 'UseSetting' }, { value: 'off', name: 'Off' },
      { value: 'required', name: 'Required' }, { value: 'none', name: 'None' } ] };
      return $;
```
