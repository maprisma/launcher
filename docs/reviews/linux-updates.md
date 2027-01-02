# Linux update review, 2027-01-02

Antigravity verified the installed-version lookup and package identity. The first review identified an assertion that stripped the build suffix inside the test and unrelated generated dock translations. The test now uses the separate version and build number fields emitted by Flutter. The translation refresh has its own commit.
