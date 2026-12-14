#!/usr/bin/env python3
"""
Generates the macOS Finder Quick Action bundle (`AutoLoad Excel.workflow`).
This Quick Action appears in BOTH:
  1. Finder right-side Preview Pane ("Quick Actions" / 快速操作 button)
  2. Finder right-click context menu ("Quick Actions" / 快速操作 -> AutoLoad Excel)
ONLY when Excel / spreadsheet files (.xlsx, .xlsm, .xls, .xlsb, .xltx, .xltm, .csv, .tsv, .ods) are selected.
"""

import os
import plistlib
import shutil
import sys
import uuid


EXCEL_UTIS = [
    "org.openxmlformats.spreadsheetml.sheet",
    "com.microsoft.excel.openxmlformats.spreadsheetml.sheet",
    "org.openxmlformats.spreadsheetml.sheet.macroenabled",
    "com.microsoft.excel.openxmlformats.spreadsheetml.sheet.macroenabled",
    "com.microsoft.excel.xls",
    "com.microsoft.excel.sheet.binary.macroenabled",
    "org.openxmlformats.spreadsheetml.template",
    "com.microsoft.excel.openxmlformats.spreadsheetml.template",
    "org.openxmlformats.spreadsheetml.template.macroenabled",
    "com.microsoft.excel.openxmlformats.spreadsheetml.template.macroenabled",
    "org.oasis-open.opendocument.spreadsheet",
    "public.comma-separated-values-text",
    "public.tab-separated-values-text",
    "public.spreadsheet",
]


def generate_workflow(output_workflow_dir: str, fallback_app_path: str) -> None:
    if os.path.exists(output_workflow_dir):
        shutil.rmtree(output_workflow_dir)

    contents_dir = os.path.join(output_workflow_dir, "Contents")
    os.makedirs(contents_dir, exist_ok=True)

    # 1. Info.plist (registers Finder Quick Action + UTI filter + Refresh icon)
    info_plist = {
        "NSServices": [
            {
                "NSBackgroundColorName": "background",
                "NSIconName": "NSTouchBarRefresh",
                "NSMenuItem": {
                    "default": "AutoLoad Excel",
                },
                "NSMessage": "runWorkflowAsService",
                "NSRequiredContext": {
                    "NSApplicationIdentifier": "com.apple.finder",
                },
                "NSSendFileTypes": EXCEL_UTIS,
            }
        ]
    }

    with open(os.path.join(contents_dir, "Info.plist"), "wb") as f:
        plistlib.dump(info_plist, f, fmt=plistlib.FMT_XML, sort_keys=True)

    # 2. document.wflow (Automator Quick Action running our lightweight Swift CLI)
    shell_command = f'''#!/bin/zsh
set -euo pipefail

BIN="$HOME/Applications/AutoLoadExcel.app/Contents/MacOS/autoload-excel"
if [ ! -x "$BIN" ]; then
    BIN="{fallback_app_path}/Contents/MacOS/autoload-excel"
fi
if [ ! -x "$BIN" ]; then
    BIN="{os.path.dirname(fallback_app_path)}/autoload-excel"
fi

if [ ! -x "$BIN" ]; then
    /usr/bin/osascript -e 'display notification "未找到 AutoLoadExcel.app，请重新运行 install.sh 安装" with title "AutoLoad Excel"'
    exit 1
fi

"$BIN" open "$@" >/dev/null 2>&1
'''

    action_uuid = str(uuid.uuid4()).upper()
    in_uuid = str(uuid.uuid4()).upper()
    out_uuid = str(uuid.uuid4()).upper()

    document_wflow = {
        "AMApplicationBuild": "523",
        "AMApplicationVersion": "2.10",
        "AMDocumentVersion": "2",
        "actions": [
            {
                "action": {
                    "AMAccepts": {
                        "Container": "List",
                        "Optional": True,
                        "Types": ["com.apple.cocoa.string"],
                    },
                    "AMActionVersion": "2.0.3",
                    "AMApplication": ["Automator"],
                    "AMParameterProperties": {
                        "COMMAND_STRING": {},
                        "CheckedForUserDefaultShell": {},
                        "inputMethod": {},
                        "shell": {},
                        "source": {},
                    },
                    "AMProvides": {
                        "Container": "List",
                        "Types": ["com.apple.cocoa.string"],
                    },
                    "ActionBundlePath": "/System/Library/Automator/Run Shell Script.action",
                    "ActionName": "Run Shell Script",
                    "ActionParameters": {
                        "COMMAND_STRING": shell_command,
                        "CheckedForUserDefaultShell": True,
                        "inputMethod": 1,  # 1 = Pass input as arguments ("$@")
                        "shell": "/bin/zsh",
                        "source": "",
                    },
                    "BundleIdentifier": "com.apple.RunShellScript",
                    "CFBundleVersion": "2.0.3",
                    "CanShowSelectedItemsWhenRun": False,
                    "CanShowWhenRun": True,
                    "Category": ["AMCategoryUtilities"],
                    "Class Name": "RunShellScriptAction",
                    "InputUUID": in_uuid,
                    "Keywords": ["Shell", "Script", "Command", "Run", "Unix"],
                    "OutputUUID": out_uuid,
                    "UUID": action_uuid,
                    "UnlocalizedApplications": ["Automator"],
                    "arguments": {
                        "0": {
                            "default value": 0,
                            "name": "inputMethod",
                            "required": "0",
                            "type": "0",
                            "uuid": "0",
                        },
                        "1": {
                            "default value": "",
                            "name": "source",
                            "required": "0",
                            "type": "0",
                            "uuid": "1",
                        },
                        "2": {
                            "default value": False,
                            "name": "CheckedForUserDefaultShell",
                            "required": "0",
                            "type": "0",
                            "uuid": "2",
                        },
                        "3": {
                            "default value": "",
                            "name": "COMMAND_STRING",
                            "required": "0",
                            "type": "0",
                            "uuid": "3",
                        },
                        "4": {
                            "default value": "/bin/sh",
                            "name": "shell",
                            "required": "0",
                            "type": "0",
                            "uuid": "4",
                        },
                    },
                    "isViewVisible": 1,
                    "location": "309.000000:253.000000",
                    "nibPath": "/System/Library/Automator/Run Shell Script.action/Contents/Resources/Base.lproj/main.nib",
                },
                "isViewVisible": 1,
            }
        ],
        "connectors": {},
        "workflowMetaData": {
            "applicationBundleID": "com.apple.finder",
            "applicationBundleIDsByPath": {
                "/System/Library/CoreServices/Finder.app": "com.apple.finder",
            },
            "applicationPath": "/System/Library/CoreServices/Finder.app",
            "applicationPaths": ["/System/Library/CoreServices/Finder.app"],
            "backgroundColorName": "systemGreenColor",
            "inputTypeIdentifier": "com.apple.Automator.fileSystemObject",
            "outputTypeIdentifier": "com.apple.Automator.nothing",
            "presentationMode": 15,
            "processesInput": False,
            "serviceApplicationBundleID": "com.apple.finder",
            "serviceApplicationPath": "/System/Library/CoreServices/Finder.app",
            "serviceInputTypeIdentifier": "com.apple.Automator.fileSystemObject",
            "serviceOutputTypeIdentifier": "com.apple.Automator.nothing",
            "serviceProcessesInput": False,
            "systemImageName": "NSTouchBarRefresh",
            "useAutomaticInputType": False,
            "workflowTypeIdentifier": "com.apple.Automator.servicesMenu",
        },
    }

    with open(os.path.join(contents_dir, "document.wflow"), "wb") as f:
        plistlib.dump(document_wflow, f, fmt=plistlib.FMT_XML, sort_keys=True)

    print(f"Generated Quick Action bundle: {output_workflow_dir}")


if __name__ == "__main__":
    if len(sys.argv) < 3:
        print("Usage: generate_quick_action.py <output_workflow_dir> <fallback_app_path>", file=sys.stderr)
        sys.exit(1)
    generate_workflow(sys.argv[1], sys.argv[2])
