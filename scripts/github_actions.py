"""Retired: the old private-repository CI helper.

It required a private repository (this one is public), always dispatched `main`, and checked evidence artifacts
against file lists from an older workflow. It is no longer maintained and stops immediately instead of acting on
outdated assumptions. Use the Actions page, or the GitHub REST API with an authorised client, as described in
GITHUB_ACTIONS.md; never paste a token into chat or Git.
"""
import sys

MESSAGE = ("scripts/github_actions.py is retired (it assumed a private repository, dispatched only main and checked "
           "an outdated list of evidence files). See GITHUB_ACTIONS.md for how to start and inspect runs.")


def main(argv=None):
    print(MESSAGE, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
