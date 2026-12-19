"""Exercise equivalent YAML and shell layouts without depending on the source layout."""

import re
import sys
from pathlib import Path

import yaml


class FixtureDumper(yaml.SafeDumper):
    def represent_str(self, value: str) -> yaml.ScalarNode:
        style = self.default_style
        if "needs.tests.result" in value:
            style = ">"
        elif "\n" in value or "--publish verify" in value:
            style = "|"
        return self.represent_scalar("tag:yaml.org,2002:str", value, style=style)


FixtureDumper.add_representer(str, FixtureDumper.represent_str)


def write_formats(source: Path, directory: Path) -> None:
    for label in ("redirect", "verify", "predicate", "rewrap"):
        workflow = yaml.load(source.read_text(), Loader=yaml.BaseLoader)
        jobs = workflow["jobs"]
        publish = jobs["publish"]
        if label == "predicate":
            publish["if"] = " ".join(publish["if"].split()).replace(" && ", "   &&  ") + "\n"
        for job in (jobs["candidate"], publish):
            for step in job["steps"]:
                run = step.get("run", "")
                command = " ".join(run.replace("\\\n", "").split())
                if label == "redirect" and "kernel-floor" in run:
                    step["run"] = re.sub(r'(?<!>)>[ \t]*"', '> "', run)
                elif "--publish verify" in command:
                    if label == "verify":
                        step["run"] = run.rstrip("\n")
                    if label == "rewrap":
                        step["run"] = command.replace(" --publish", " \\\n    --publish") + "\n"
                elif label == "verify" and "--publish release" in command:
                    step["run"] = run.rstrip("\n") + "\n"
        # Re-emit without source comments, varying key order, quotes and indentation.
        text = yaml.dump(workflow, Dumper=FixtureDumper, default_style="'" if label == "verify" else '"',
                         indent=4, width=70, sort_keys=label == "predicate")
        text = re.sub(r"(?m)^( *)- ", r"\n\1- ", text)
        (directory / f"{label}.fixture").write_text("# Alternate layout\n" + text.replace("\n", "  \n", 1))


if __name__ == "__main__":
    write_formats(Path(sys.argv[1]), Path(sys.argv[2]))
