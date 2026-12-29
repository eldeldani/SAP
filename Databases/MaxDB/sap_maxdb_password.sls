{#-
  sap_maxdb_password.sls

  Changes the passwords of the MaxDB standard users of an SAP system (CONTROL, SUPERDBA and
  the schema user) and updates the XUSER keys of <sid>adm and sqd<sid> that use them, with
  sap_maxdb_password.sh (Databases/MaxDB in the repository). System types: ABAP (SAP<SID>),
  NetWeaver Java (SAP<SID>DB) and SAP Content Server (SAPR3).

  Version: 1.3.0 (2026-12-29)  -  uses sap_maxdb_password.sh >= 1.2.0
  History:
    1.0.0 - 2026-12-28 - First version (passwords in pillar).
    1.1.0 - 2026-12-28 - One new password for all users, read from a plain file next to this
                         sls; parameters as top-level pillar keys (SID, users, mode, dry_run).
    1.2.0 - 2026-12-28 - The new password is passed in the pillar on the command line (password).
    1.3.0 - 2026-12-29 - NetWeaver Java and Content Server (pillar type); SID can also be a MaxDB
                         database of the minion (sqd<sid> exists), e.g. the Content Server database.

  Files on the master, in the same directory of file_roots (e.g. /srv/salt):
    sap_maxdb_password.sls   this file
    sap_maxdb_password.sh    the script

  The new password is the same for every user changed: 8-18 letters and digits, starting with a
  letter. Lower case letters only with MaxDB >= 7.9.10 (SAP Note 2836809, checked by the script)
  and never for the Content Server SAPR3 user (KBA 3013659). It goes to the script as
  environment variables, not as an argument. Note: a password on the salt command line stays in the shell history and in the
  Salt job cache of the master (keep_jobs, 24 h by default).

  Steps (distributed system: first the database host, then the application servers):
    salt '<db host>'   state.apply sap_maxdb_password pillar='{"SID": "PRD", "password": "NEWPASSWORD1", "dry_run": true}'
    salt '<db host>'   state.apply sap_maxdb_password pillar='{"SID": "PRD", "password": "NEWPASSWORD1"}'
    salt '<app hosts>' state.apply sap_maxdb_password pillar='{"SID": "PRD", "password": "NEWPASSWORD1"}'
  Content Server (database SID, e.g. NCQ):
    salt '<cs host>'   state.apply sap_maxdb_password pillar='{"SID": "NCQ", "password": "NEWPASSWORD1", "dry_run": true}'
  Afterwards, the manual steps the script shows at the end: Java secure store and restart,
  report RSCMSPWS for Content Server, DB59, Database Studio.

  Pillar (command line):
    SID       (required) SAP SID detected on the minion (/usr/sap/sapservices), or MaxDB
              database of the minion (sqd<sid> exists), e.g. the Content Server database
    password  (required) new password for the users changed
    users     users to change, list or comma separated. Default: control,superdba,sapsid
    mode      auto (default) | db | xuser. auto = db on the database host (sqd<sid> exists),
              xuser on application servers (only XUSER keys are updated)
    type      auto (default) | abap | java | cs. auto: detected by the script
    dry_run   true -> show what would be done, change nothing. Default: false
    current_superdba  only to change sapsid without changing superdba: current SUPERDBA password
-#}
{%- set sls_version = '1.3.0' %}
{%- set script = '/usr/local/sbin/sap_maxdb_password.sh' %}

{%- set sid = salt['pillar.get']('SID', '') | string | upper %}
{%- set users = salt['pillar.get']('users', 'control,superdba,sapsid') %}
{%- set users = users.split(',') if users is string else users %}
{%- set users = users | map('string') | map('trim') | map('lower') | reject('equalto', '') | list %}
{%- set mode = salt['pillar.get']('mode', 'auto') | string | lower %}
{%- set type = salt['pillar.get']('type', 'auto') | string | lower %}
{%- set dry_run = salt['pillar.get']('dry_run', False) | to_bool %}
{%- set current_superdba = salt['pillar.get']('current_superdba', '') | string %}

{%- set password = salt['pillar.get']('password', '') | string | trim %}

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

{#- A MaxDB database of the minion (e.g. Content Server database) is also accepted #}
{%- set is_maxdb = sid and salt['file.search']('/etc/passwd', '^sqd' ~ (sid | lower) ~ ':') %}

{%- set bad_users = [] %}
{%- for u in users %}
{%-   if u not in ['control', 'superdba', 'sapsid'] %}{% do bad_users.append(u) %}{% endif %}
{%- endfor %}

{%- if not sid or (sid not in detected and not is_maxdb) %}
sap_maxdb_password_bad_sid:
  test.fail_without_changes:
    - name: "SID '{{ sid }}' is neither an SAP instance nor a MaxDB database (sqd{{ sid | lower }}) on this minion. Detected SIDs: {{ detected | join(', ') or 'none' }}"

{%- elif bad_users or not users %}
sap_maxdb_password_bad_users:
  test.fail_without_changes:
    - name: "users must be control, superdba and/or sapsid. Wrong: {{ bad_users | join(', ') or 'empty' }}"

{%- elif mode not in ['auto', 'db', 'xuser'] %}
sap_maxdb_password_bad_mode:
  test.fail_without_changes:
    - name: "mode must be auto, db or xuser (got '{{ mode }}')"

{%- elif type not in ['auto', 'abap', 'java', 'cs'] %}
sap_maxdb_password_bad_type:
  test.fail_without_changes:
    - name: "type must be auto, abap, java or cs (got '{{ type }}')"

{%- elif not password %}
sap_maxdb_password_no_password:
  test.fail_without_changes:
    - name: "No new password: add it to the pillar, e.g. pillar='{\"SID\": \"{{ sid }}\", \"password\": \"NEWPASSWORD1\"}'"

{%- else %}
sap_maxdb_password_version:
  test.succeed_without_changes:
    - name: "sap_maxdb_password.sls {{ sls_version }}: SID {{ sid }}, users {{ users | join(', ') }}, mode {{ mode }}, type {{ type }}{{ ', DRY RUN' if dry_run else '' }}"

sap_maxdb_password_script:
  file.managed:
    - name: {{ script }}
    - source: salt://sap_maxdb_password.sh
    - user: root
    - group: root
    - mode: '0750'

sap_maxdb_password_run:
  cmd.run:
    - name: {{ script }}{% if dry_run %} --dry-run{% endif %} --sid {{ sid }} --users {{ users | join(',') }} --mode {{ mode }} --type {{ type }}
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
