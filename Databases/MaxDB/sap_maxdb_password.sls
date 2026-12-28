{#-
  sap_maxdb_password.sls

  Changes the passwords of the MaxDB standard users of an SAP ABAP system (CONTROL,
  SUPERDBA, SAP<SID>) and updates the XUSER keys of <sid>adm and sqd<sid> that use them,
  with sap_maxdb_password.sh (Databases/MaxDB in the repository).

  Version: 1.0.0 (2026-12-28)  -  uses sap_maxdb_password.sh >= 1.0.0

  Expected files on the master (file_roots):
    salt://sap_maxdb_password.sh
    salt://sap_maxdb_password.sls  (this file)

  Passwords: NEVER on the command line. Put them in a pillar file on the master, readable
  only by root and assigned only to the minions concerned in the pillar top.sls (or encrypted
  with the Salt GPG renderer). Delete them from the pillar when the change is done.
  8-18 characters, upper case letters and digits, starting with a letter.

    # /srv/pillar/maxdb_password_prd.sls
    maxdb_password:
      new:
        control:  NEWCONTROLPW1
        superdba: NEWSUPERDBA1
        sapsid:   NEWSAPSIDPW1
      current_superdba: OLDSUPERDBA1   # only to change sapsid without changing superdba

  The other parameters can come from the same pillar or from the command line:
    SID       (required) SAP SID detected on the minion (/usr/sap/sapservices)
    users     list of users to change. Default: [control, superdba, sapsid]
    mode      auto (default) | db | xuser. auto = db on the database host (sqd<sid> exists),
              xuser on application servers (only XUSER keys are updated)
    dry_run   true -> show what would be done, change nothing. Default: false

  Distributed systems: first the database host, then the application servers:
    salt '<db host>'  state.apply sap_maxdb_password pillar='{"maxdb_password": {"SID": "PRD", "dry_run": true}}'
    salt '<db host>'  state.apply sap_maxdb_password pillar='{"maxdb_password": {"SID": "PRD"}}'
    salt '<app hosts>' state.apply sap_maxdb_password pillar='{"maxdb_password": {"SID": "PRD"}}'
-#}
{%- set sls_version = '1.0.0' %}
{%- set script = '/usr/local/sbin/sap_maxdb_password.sh' %}
{%- set cfg = salt['pillar.get']('maxdb_password', {}) %}
{%- set sid = cfg.get('SID', '') | string | upper %}
{%- set users = cfg.get('users', ['control', 'superdba', 'sapsid']) %}
{%- set users = users if users is not string else users.split(',') %}
{%- set users = users | map('lower') | map('trim') | list %}
{%- set mode = cfg.get('mode', 'auto') | string | lower %}
{%- set dry_run = cfg.get('dry_run', False) | to_bool %}
{%- set new = cfg.get('new', {}) %}
{%- set current_superdba = cfg.get('current_superdba', '') | string %}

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
{%- set missing_pw = [] %}
{%- for u in users %}
{%-   if u not in ['control', 'superdba', 'sapsid'] %}{% do bad_users.append(u) %}
{%-   elif not new.get(u) %}{% do missing_pw.append(u) %}{% endif %}
{%- endfor %}

{%- if not sid or sid not in detected %}
sap_maxdb_password_bad_sid:
  test.fail_without_changes:
    - name: "maxdb_password:SID '{{ sid }}' is not an SAP instance on this minion. Detected SIDs: {{ detected | join(', ') or 'none' }}"

{%- elif bad_users or not users %}
sap_maxdb_password_bad_users:
  test.fail_without_changes:
    - name: "maxdb_password:users must be a list of control, superdba, sapsid. Wrong: {{ bad_users | join(', ') or 'empty list' }}"

{%- elif mode not in ['auto', 'db', 'xuser'] %}
sap_maxdb_password_bad_mode:
  test.fail_without_changes:
    - name: "maxdb_password:mode must be auto, db or xuser (got '{{ mode }}')"

{%- elif missing_pw %}
sap_maxdb_password_missing_pw:
  test.fail_without_changes:
    - name: "Missing pillar maxdb_password:new:{{ missing_pw | join(', maxdb_password:new:') }} (put the passwords in a pillar file, not on the command line)"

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
    # Passwords go to the script as environment variables, never as arguments
    - env:
      {%- for u in users %}
      - NEW_PW_{{ u | upper }}: {{ new.get(u) | string | yaml_squote }}
      {%- endfor %}
      {%- if current_superdba %}
      - CUR_PW_SUPERDBA: {{ current_superdba | yaml_squote }}
      {%- endif %}
{%- endif %}
