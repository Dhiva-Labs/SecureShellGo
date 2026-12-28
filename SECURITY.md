# Security policy

## Reporting a vulnerability

Please don't open a public issue or pull request for a security problem.
Report it privately in one of these ways:

- On GitHub, open the **Security** tab of this repository and choose
  **Report a vulnerability**.
- Email reachout@dhivalabs.com with "SecureShell Go security" in the subject.

Say what you found, how to reproduce it, which version you used, and what an
attacker could do with it. Leave out real passwords, keys and personal data.

## What happens next

- You get an answer within 3 days.
- The problem is fixed in private and released, and then published. You are
  credited if you want to be.

## Supported versions

Only the newest release gets security fixes.

## Of special interest

- Host keys: accepting a changed or unknown key without asking.
- Passwords and private keys: reading them out of the app's storage or logs.
- The AI Bridge: an assistant that reads a blocked file, or changes a server
  without the access the user gave it.
- A hostile server that attacks the app.
