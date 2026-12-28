"""Classify an installer run without retaining raw output or secrets.

Call only on trusted result records; transport isolation is a separate step.
A zero exit status alone is not sufficient. Progress is never a result.
"""

PREFIX = 'AX_INSTALL_RESULT='
WARNING_CODES = frozenset({
    'web_page', 'warp_depth', 'warp_nightly', 'warp_connect', 'cron_setup',
    'oxidns_setup', 'bot_setup', 'fail2ban_unavailable', 'status_report', 'user_link',
})


def classify_result(returncode, records, *, bot_deferred=False):
    """Return (status, tuple of fixed diagnostic codes), never raw records."""
    if returncode != 0:
        return 'failed', ('installer_exit',)
    if len(records) != 1:
        return 'failed', ('result_protocol',)
    record = records[0]
    if record == PREFIX + 'completed':
        warnings = ()
    elif record.startswith(PREFIX + 'warnings:'):
        warnings = tuple(record[len(PREFIX + 'warnings:'):].split(','))
        if any(code not in WARNING_CODES for code in warnings):
            return 'failed', ('result_protocol',)
        if len(set(warnings)) != len(warnings):
            return 'failed', ('result_protocol',)
    else:
        return 'failed', ('result_protocol',)
    if bot_deferred:
        warnings += ('bot_deferred',)
    return ('warnings' if warnings else 'completed'), warnings
