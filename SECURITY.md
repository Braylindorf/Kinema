# Security

Please report suspected vulnerabilities privately through **Security → Report a vulnerability**
on the Kinema repository when available. Keep exploit details and sensitive files out of public issues.

Include the Kinema build, macOS version, Apple chip, a description of the impact and the smallest
steps that reproduce it. A synthetic sample can help with media, project, interchange or LUT parsing.
Remove personal paths and identifying footage from attachments.

The release build is signed ad hoc. This signature checks the bundle's integrity and carries no
verified publisher identity. The release process also produces a SHA-256 checksum for each ZIP.
If the expected checksum or signature fails, discard the copy.
