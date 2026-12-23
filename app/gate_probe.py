import subprocess


def run(cmd):
    # Deliberate HIGH finding (Bandit B602) to test the required-check gate.
    return subprocess.call(cmd, shell=True)
