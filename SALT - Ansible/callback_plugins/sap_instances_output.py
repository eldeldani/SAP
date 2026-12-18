# -*- coding: utf-8 -*-
# Ansible callback for sap_instances.yml: prints the output of sap_instances.sh as plain
# terminal text, so its layout and ANSI colours are shown as on the host, instead of a
# JSON list of strings.
#
# Install: keep this file in a directory named "callback_plugins" next to sap_instances.yml
# (Ansible loads playbook-adjacent callback plugins automatically) and run the playbook
# with -e sap_color_output=true.
#
# It only acts on the task "Execute SAP Instances script" and only when its output contains
# ANSI colour codes (sap_color_output=true sets USE_COLOR=always for the script). Without
# colours, the playbook's normal debug task shows the output.
from __future__ import absolute_import, division, print_function
__metaclass__ = type

DOCUMENTATION = '''
    name: sap_instances_output
    type: notification
    short_description: Shows the sap_instances.sh output as plain terminal text with colours
    description:
      - Prints the stdout of the task "Execute SAP Instances script" of sap_instances.yml as it is,
        so the terminal renders the ANSI colours of sap_instances.sh.
'''

from ansible.plugins.callback import CallbackBase

TASK_NAME = 'Execute SAP Instances script'
ESC = '\x1b['


class CallbackModule(CallbackBase):
    CALLBACK_VERSION = 2.0
    CALLBACK_TYPE = 'notification'
    CALLBACK_NAME = 'sap_instances_output'
    # Loaded without being listed in callbacks_enabled (both names for old and new Ansible)
    CALLBACK_NEEDS_ENABLED = False
    CALLBACK_NEEDS_WHITELIST = False

    def _show(self, result):
        if result._task.get_name() != TASK_NAME:
            return
        res = result._result or {}
        stdout = res.get('stdout') or ''
        if ESC not in stdout:
            return
        host = result._host.get_name()
        self._display.display(u'\n\x1b[1;35m>>>>>>>>>> %s <<<<<<<<<<\x1b[0m' % host)
        self._display.display(stdout)
        stderr = res.get('stderr') or ''
        if stderr:
            self._display.display(stderr)

    def v2_runner_on_ok(self, result):
        self._show(result)

    def v2_runner_on_failed(self, result, ignore_errors=False):
        self._show(result)
