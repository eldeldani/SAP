{#-
  sap_maxdb_password.sls

  Changes the passwords of the MaxDB standard users of an SAP ABAP system (CONTROL,
  SUPERDBA, SAP<SID>) and updates the XUSER keys of <sid>adm and sqd<sid> that use them,
  with sap_maxdb_password.sh (Databases/MaxDB in the repository).

  Version: 1.1.0 (2026-12-28)  -  uses sap_maxdb_password.sh >= 1.0.0
  History:
    1.0.0 - 2026-12-28 - First version (passwords in pillar).
    1.1.0 - 2026-12-28 - One new password for all users, read from a plain file next to this
                         sls; parameters as top-level pillar keys (SID, users, mode, dry_run).

  Files on the master, all in the same directory of file_roots (e.g. /srv/salt):
    sap_maxdb_password.sls   this file
    sap_maxdb_password.sh    the script
    sap_maxdb_password.txt   the new password, on the first line (create it only for the change)
  The password is the same for every user changed: 8-18 characters, upper case letters and
  digits, starting with a letter.

  IMPORTANT: while sap_maxdb_password.txt exists, any minion can download it (salt://).
  Create it right before the change, chmod 600, and delete it right after. The copy that Salt
  caches on the minion is deleted at the end of every run.

  Steps (distributed system: first the database host, then the application servers):
    echo 'NEWPASSWORD1' > /srv/salt/sap_maxdb_password.txt; chmod 600 /srv/salt/sap_maxdb_password.txt
    salt '<db host>'   state.apply sap_maxdb_password pillar='{"SID": "PRD", "dry_run": true}'
    salt '<db host>'   state.apply sap_maxdb_password pillar='{"SID": "PRD"}'
    salt '<app hosts>' state.apply sap_maxdb_password pillar='{"SID": "PRD"}'
    rm /srv/salt/sap_maxdb_password.txt

  Pillar (command line):
    SID       (required) SAP SID detected on the minion (/usr/sap/sapservices)
    users     users to change, list or comma separated. Default: control,superdba,sapsid
    mode      auto (default) | db | xuser. auto = db on the database host (sqd<sid> exists),
              xuser on application servers (only XUSER keys are updated)
    dry_run   true -> show what would be done, change nothing. Default: false
    current_superdba  only to change sapsid without changing superdba: current SUPERDBA password
-#}
{%- set sls_version = '1.1.0' %}
{%- set script = '/usr/local/sbin/sap_maxdb_password.sh' %}
{%- set pw_source = 'salt://sap_maxdb_password.txt' %}

{%- set sid = salt['pillar.get']('SID', '') | string | upper %}
{%- set users = salt['pillar.get']('users', 'control,superdba,sapsid') %}
{%- set users = users.split(',') if users is string else users %}
{%- set users = users | map('string') | map('trim') | map('lower') | reject('equalto', '') | list %}
{%- set mode = salt['pillar.get']('mode', 'auto') | string | lower %}
{%- set dry_run = salt['pillar.get']('dry_run', False) | to_bool %}
{%- set current_superdba = salt['pillar.get']('current_superdba', '') | string %}

{#- New password: first line of salt://sap_maxdb_password.txt #}
{%- set pw_text = salt['cp.get_file_str'](pw_source) %}
{%- set pw_lines = (pw_text | string).splitlines() if pw_text else [] %}
{%- set password = pw_lines[0].strip() if pw_lines else '' %}
{%- set pw_cached = salt['cp.is_cached'](pw_source) %}

{#- SIDs of the SAP instances on the minion (same detection as sap_instances.sh) #}
{%- set detected = [] %}
{%- if salt['file.file_exists']('/usr/sap/sapservices') %}
{%-   for line in salt['file.read']('/usr/sap/sapservices').splitlines() %}
{%-     if not line.strip().startswith('#') %}
{%-       set m = line | regex_search('/usr/sap/([A-Za-z0-9]{3})/SYS/profile/') %}
{%-       if m and (m[0] | upper) not in detected %}{% do detected.append(m[0] | upper) %}{% endif %}
{%-     endif %}
{%-   endfor %}
{%- endif %}

{%- set bad_users = [] %}
{%- for u in users %}
{%-   if u not in ['control', 'superdba', 'sapsid'] %}{% do bad_users.append(u) %}{% endif %}
{%- endfor %}

{%- if not sid or sid not in detected %}
sap_maxdb_password_bad_sid:
  test.fail_without_changes:
    - name: "SID '{{ sid }}' is not an SAP instance on this minion. Detected SIDs: {{ detected | join(', ') or 'none' }}"

{%- elif bad_users or not users %}
sap_maxdb_password_bad_users:
  test.fail_without_changes:
    - name: "users must be control, superdba and/or sapsid. Wrong: {{ bad_users | join(', ') or 'empty' }}"

{%- elif mode not in ['auto', 'db', 'xuser'] %}
sap_maxdb_password_bad_mode:
  test.fail_without_changes:
    - name: "mode must be auto, db or xuser (got '{{ mode }}')"

{%- elif not password %}
sap_maxdb_password_no_password:
  test.fail_without_changes:
    - name: "No new password: put it on the first line of sap_maxdb_password.txt, in the same directory as sap_maxdb_password.sls on the master"

{%- else %}
sap_maxdb_password_version:
  test.succeed_without_changes:
    - name: "sap_maxdb_password.sls {{ sls_version }}: SID {{ sid }}, users {{ users | join(', ') }}, mode {{ mode }}{{ ', DRY RUN' if dry_run else '' }}"

sap_maxdb_password_script:
  file.managed:
    - name: {{ script }}
    - source: salt://sap_maxdb_password.sh
    - user: root
    - group: root
    - mode: '0750'

sap_maxdb_password_run:
  cmd.run:
    - name: {{ script }}{% if dry_run %} --dry-run{% endif %} --sid {{ sid }} --users {{ users | join(',') }} --mode {{ mode }}
    - timeout: 900
    - require:
      - file: sap_maxdb_password_script
    # The password goes to the script as environment variables, never as an argument
    - env:
      {%- for u in users %}
      - NEW_PW_{{ u | upper }}: {{ password | yaml_squote }}
      {%- endfor %}
      {%- if current_superdba %}
      - CUR_PW_SUPERDBA: {{ current_superdba | yaml_squote }}
      {%- endif %}
{%- endif %}

{%- if pw_cached %}

# The minion keeps a copy of salt://sap_maxdb_password.txt in its cache: delete it, whatever the result
sap_maxdb_password_cache_cleanup:
  file.absent:
    - name: {{ pw_cached }}
    - order: last
{%- endif %}
