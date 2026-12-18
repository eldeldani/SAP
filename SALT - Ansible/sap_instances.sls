{#-
  Deploys and runs sap_instances.sh (>= 2.1.0) on the minion.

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
{%- else %}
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
