{#-
  sap_preflight.sls

  Runs the SAP pre-installation checks (SAP specifics/SAP in Azure) on the
  targeted minions:
    - sap_preflight_sles.sh   OS checks (SLES 15)
    - sap_preflight_azure.sh  Azure checks (VM type, Accelerated Networking,
                              Azure Extension for SAP, disks...)
  The scripts are read-only. Results stay on the minion in {{ workdir }}
  (text + JSON) and are shown in the state output.

  Expected files on the master (file_roots):
    salt://sap_preflight/sap_preflight_sles.sh
    salt://sap_preflight/sap_preflight_azure.sh
    salt://sap_preflight/azure_sap_supported_vm_types.txt   (fallback lists, optional)
    salt://sap_preflight/azure_hana_certified_vm_types.txt
  and this file as salt://sap_preflight.sls (or sap_preflight/init.sls).

  Pillar (all optional), e.g.:
    salt 'TYSV058*' state.apply sap_preflight pillar='{"preflight": {"profile": "hana", "hana_rev": "79.04", "hana_workload": "oltp"}}'

    preflight:
      profile: hana            # hana | app
      checks: [sles, azure]    # sles, azure or both
      hana_rev: ""             # HANA revision to install, e.g. 79.04
      hana_workload: ""        # oltp | oltp-scaleout | olap | olap-scaleout | b1
      saptune_solution: ""     # force a saptune solution
      with_az: false           # query Azure Resource Manager with az CLI
      offline: false           # do not download the VM lists
      fail_on_fail: true       # state fails when a check reports FAIL (exit code 2)
-#}
{%- set pf = salt['pillar.get']('preflight', {}) %}
{%- set profile = pf.get('profile', 'hana') %}
{%- set checks = pf.get('checks', ['sles', 'azure']) %}
{%- if checks is string %}{% set checks = checks.split(',') %}{% endif %}
{%- set hana_rev = pf.get('hana_rev', '') | string %}
{%- set hana_workload = pf.get('hana_workload', '') %}
{%- set saptune_solution = pf.get('saptune_solution', '') %}
{%- set fail_on_fail = pf.get('fail_on_fail', True) %}
{%- set workdir = '/var/tmp/sap_preflight' %}
{%- set ok_codes = [0, 1] if fail_on_fail else [0, 1, 2] %}

{%- if profile not in ['hana', 'app'] %}
sap_preflight_invalid_profile:
  test.fail_without_changes:
    - name: "preflight:profile must be hana or app (got {{ profile }})"
{%- else %}

sap_preflight_workdir:
  file.directory:
    - name: {{ workdir }}
    - mode: '0700'

{%- if 'sles' in checks %}

sap_preflight_sles_script:
  file.managed:
    - name: {{ workdir }}/sap_preflight_sles.sh
    - source: salt://sap_preflight/sap_preflight_sles.sh
    - mode: '0750'
    - require:
      - file: sap_preflight_workdir

sap_preflight_sles_run:
  cmd.run:
    - name: >-
        {{ workdir }}/sap_preflight_sles.sh --profile {{ profile }}
        --json {{ workdir }}/{{ grains['id'] }}_sles.json
        {%- if hana_rev %} --hana-rev {{ hana_rev }}{% endif %}
        {%- if saptune_solution %} --saptune-solution {{ saptune_solution }}{% endif %}
        > {{ workdir }}/{{ grains['id'] }}_sles.txt 2>&1;
        rc=$?; cat {{ workdir }}/{{ grains['id'] }}_sles.txt; exit $rc
    - shell: /bin/bash
    - env:
      - NO_COLOR: '1'
    - success_retcodes: {{ ok_codes }}
    - require:
      - file: sap_preflight_sles_script
{%- endif %}

{%- if 'azure' in checks %}

sap_preflight_azure_script:
  file.managed:
    - name: {{ workdir }}/sap_preflight_azure.sh
    - source: salt://sap_preflight/sap_preflight_azure.sh
    - mode: '0750'
    - require:
      - file: sap_preflight_workdir

{#- Fallback copies, used only when the minion cannot download the lists.
    Copied only if they exist on the master. #}
{%- set master_files = salt['cp.list_master']() %}
{%- for lst in ['azure_sap_supported_vm_types.txt', 'azure_hana_certified_vm_types.txt'] %}
{%- if 'sap_preflight/' ~ lst in master_files %}

sap_preflight_list_{{ loop.index }}:
  file.managed:
    - name: {{ workdir }}/{{ lst }}
    - source: salt://sap_preflight/{{ lst }}
    - mode: '0640'
    - require:
      - file: sap_preflight_workdir
{%- endif %}
{%- endfor %}

sap_preflight_azure_run:
  cmd.run:
    - name: >-
        {{ workdir }}/sap_preflight_azure.sh --profile {{ profile }}
        --json {{ workdir }}/{{ grains['id'] }}_azure.json
        {%- if hana_workload %} --hana-workload {{ hana_workload }}{% endif %}
        {%- if pf.get('with_az', False) %} --with-az{% endif %}
        {%- if pf.get('offline', False) %} --offline{% endif %}
        > {{ workdir }}/{{ grains['id'] }}_azure.txt 2>&1;
        rc=$?; cat {{ workdir }}/{{ grains['id'] }}_azure.txt; exit $rc
    - shell: /bin/bash
    - env:
      - NO_COLOR: '1'
    - success_retcodes: {{ ok_codes }}
    - require:
      - file: sap_preflight_azure_script
{%- endif %}


{%- endif %}
