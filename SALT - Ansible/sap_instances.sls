{#-
  Deploys and runs sap_instances.sh on the minion.

  Version: 1.2.0 (2026-12-18)  -  requires sap_instances.sh >= 2.3.0
  History:
    1.0.0 - 2026-11-30 - Adapted to sap_instances.sh 2.1.0: pillar validation, status commands rc=1 not a
                         failure (fail_on_status), script in /usr/local/sbin, dry_run, env, timeout.
    1.1.0 - 2026-12-18 - instance_stop/instance_start/instance_restart and SN pillar (script >= 2.3.0).
    1.2.0 - 2026-12-18 - Own version; checks the version of salt://sap_instances.sh before deploying it.

  Examples:
    salt '<minion>' state.apply sap_instances pillar='{"command": "all_status", "SID": "all"}'
    salt '<minion>' state.apply sap_instances pillar='{"command": "system_stop", "SID": "PRD", "dry_run": true}'
    salt -t 7200 '<minion>' state.apply sap_instances pillar='{"command": "all_stop"}'   (long stop/start: raise -t)
    salt '<minion>' state.apply sap_instances pillar='{"command": "instance_restart", "SID": "PRD", "SN": "01"}'

  Pillar:
    command         (required) sap_instances.sh command
    SID             SID, DB name (e.g. PRD or HDP@HDP) or all. Default: all
    SN              instance number (00-99), required for instance_stop/instance_start/instance_restart
    dry_run         true -> script runs with --dry-run. Default: false
    fail_on_status  true -> status commands fail when something is not running. Default: false
    env             extra environment for the script, e.g. {"HA_ABORT": "1"}
    run_timeout     max seconds for the script. Default: 7200
-#}
{%- set sls_version = '1.2.0' %}
{%- set min_script_version = '2.3.0' %}
{#- Version of the script on the Salt master (salt://sap_instances.sh), '0' if not found #}
{%- set script_match = salt['cp.get_file_str']('salt://sap_instances.sh') | string | regex_search('SCRIPT_VERSION="([0-9.]+)"') %}
{%- set script_version = script_match[0] if script_match else '0' %}
{%- set script_version_ok = (script_version.split('.') | map('int') | list) >= (min_script_version.split('.') | map('int') | list) %}
{%- set allowed_commands = ['instance_list', 'instance_status', 'instance_status_det', 'instance_version',
                            'instance_stop', 'instance_start', 'instance_restart',
                            'system_status', 'system_stop', 'system_start', 'system_restart',
                            'db_list', 'db_status', 'db_stop', 'db_start', 'db_restart', 'db_type',
                            'all_stop', 'all_start', 'all_restart', 'all_status', 'version', 'help'] %}
{#- Read-only commands: rc=1 only means "something is not running", not an execution error #}
{%- set status_commands = ['instance_list', 'instance_status', 'instance_status_det', 'instance_version',
                           'system_status', 'db_list', 'db_status', 'db_type', 'all_status', 'version', 'help'] %}
{%- set script = '/usr/local/sbin/sap_instances.sh' %}
{%- set command = salt['pillar.get']('command', '') | string %}
{%- set sid = salt['pillar.get']('SID', 'all') | string %}
{%- set sn = salt['pillar.get']('SN', '') | string %}
{%- set sn_commands = ['instance_stop', 'instance_start', 'instance_restart'] %}
{%- if sid in ['', 'None'] %}{% set sid = 'all' %}{% endif %}
{%- set dry_run = salt['pillar.get']('dry_run', False) | to_bool %}
{%- set fail_on_status = salt['pillar.get']('fail_on_status', False) | to_bool %}
{%- set env = salt['pillar.get']('env', {}) %}
{%- set run_timeout = salt['pillar.get']('run_timeout', 7200) | int %}

{%- if command not in allowed_commands
      or not (sid | regex_match('^([A-Za-z0-9]{3}(@[A-Za-z0-9]{3})?|all|ALL)$'))
      or (sn and not (sn | regex_match('^([0-9]{1,2})$')))
      or (command in sn_commands and (not sn or sid | lower == 'all')) %}
sap_instances_invalid_parameters:
  test.fail_without_changes:
    - name: "Invalid pillar: command='{{ command }}' SID='{{ sid }}' SN='{{ sn }}'. instance_stop/start/restart need SID and SN. Allowed commands: {{ allowed_commands | join(', ') }}"
{%- elif not script_version_ok %}
sap_instances_script_too_old:
  test.fail_without_changes:
    - name: "salt://sap_instances.sh on the Salt master is version {{ script_version }}, but sap_instances.sls {{ sls_version }} needs sap_instances.sh >= {{ min_script_version }}. Copy the current script from the repository."
{%- else %}
sap_instances_version:
  test.succeed_without_changes:
    - name: "sap_instances.sls {{ sls_version }} deploying sap_instances.sh {{ script_version }}"

sap_instances_script:
  file.managed:
    - name: {{ script }}
    - source: salt://sap_instances.sh
    - user: root
    - group: root
    - mode: '0750'

sap_instances_run:
  cmd.run:
    - name: {{ script }}{% if dry_run %} --dry-run{% endif %} {{ command }} {{ sid }}{% if command in sn_commands %} {{ sn }}{% endif %}
    - timeout: {{ run_timeout }}
    - require:
      - file: sap_instances_script
    {%- if command in status_commands and not fail_on_status %}
    - success_retcodes: [1]
    {%- endif %}
    {%- if env %}
    - env: {{ env | json }}
    {%- endif %}
{%- endif %}
