#!/usr/bin/env python3

from __future__ import annotations

import argparse
import csv
import io
import ipaddress
import os
import shutil
import subprocess
import sys
import uuid
import zipfile
from collections import OrderedDict, defaultdict
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path, PurePosixPath
from typing import Any
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

DATE_TIME_FORMAT = "%Y-%m-%d %H:%M:%S"
SUPPORTED_DATE_TIME_FORMATS = (
    DATE_TIME_FORMAT,
    "%Y-%m-%dT%H:%M:%SZ",
    "%Y-%m-%dT%H:%M:%S.%fZ",
)
NULL_TOKEN = r"\N"
VISIT_ID_NAMESPACE = uuid.UUID("5fb2b75c-38f8-4b42-a8f1-6e5d4f591ad6")

WEBSITE_EVENT_REQUIRED_COLUMNS = {
    "session_id",
    "event_id",
    "created_at",
    "url_path",
}

WEBSITE_EVENT_OUTPUT_COLUMNS = [
    "event_id",
    "website_id",
    "session_id",
    "visit_id",
    "created_at",
    "url_path",
    "url_query",
    "utm_source",
    "utm_medium",
    "utm_campaign",
    "utm_content",
    "utm_term",
    "referrer_path",
    "referrer_query",
    "referrer_domain",
    "page_title",
    "gclid",
    "fbclid",
    "msclkid",
    "ttclid",
    "li_fat_id",
    "twclid",
    "event_type",
    "event_name",
    "tag",
    "hostname",
    "lcp",
    "inp",
    "cls",
    "fcp",
    "ttfb",
]

SESSION_OUTPUT_COLUMNS = [
    "session_id",
    "website_id",
    "browser",
    "os",
    "device",
    "screen",
    "language",
    "country",
    "region",
    "city",
    "distinct_id",
    "created_at",
]

SESSION_DATA_OUTPUT_COLUMNS = [
    "session_data_id",
    "website_id",
    "session_id",
    "data_key",
    "string_value",
    "number_value",
    "date_value",
    "data_type",
    "distinct_id",
    "created_at",
]

EVENT_DATA_OUTPUT_COLUMNS = [
    "event_data_id",
    "website_id",
    "website_event_id",
    "data_key",
    "string_value",
    "number_value",
    "date_value",
    "data_type",
    "created_at",
]

UNMATCHED_EVENT_DATA_COLUMNS = [
    "website_id",
    "session_id",
    "event_id",
    "url_path",
    "event_name",
    "data_key",
    "string_value",
    "number_value",
    "date_value",
    "data_type",
    "created_at",
    "match_reason",
]


class UserError(Exception):
    pass


@dataclass
class LoadedExport:
    website_event_rows: list[dict[str, Any]]
    event_data_rows: list[dict[str, Any]]
    session_data_rows: list[dict[str, Any]]


@dataclass
class TableOutput:
    name: str
    columns: list[str]
    rows: list[dict[str, Any]]
    path: Path


@dataclass
class TransformResult:
    tables: list[TableOutput]
    website_event_source_count: int
    website_event_deduped_count: int
    duplicate_event_count: int
    unmatched_event_data_rows: list[dict[str, Any]]
    matched_event_data_count: int


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Transform a cloud.umami.is export into self-hosted Umami import CSVs, "
            "and optionally load them into PostgreSQL with psql."
        )
    )
    parser.add_argument(
        "--input",
        required=True,
        help="Path to an extracted Umami export directory or the original export zip.",
    )
    parser.add_argument(
        "--website-id",
        required=True,
        help=(
            "Destination website_id from the self-hosted Umami instance. "
            "In Umami, open the website, choose Settings/Edit, and copy the Website ID."
        ),
    )
    parser.add_argument(
        "--output-dir",
        default="umami-import-output",
        help="Directory where generated import CSV files should be written.",
    )
    parser.add_argument(
        "--shift-timezone",
        help=(
            "Optional IANA timezone to write the output timestamps in. "
            "The importer always parses the export timestamp first; when this flag is set, "
            "it treats the export value as UTC and converts it to the timezone you provide. "
            'Examples: "Etc/UTC", "Europe/Oslo", or "America/New_York".'
        ),
    )
    parser.add_argument(
        "--import-to-db",
        action="store_true",
        help="Run psql \\copy commands after generating the CSV files.",
    )
    parser.add_argument(
        "--replace-website-data",
        action="store_true",
        help=(
            "Only valid with --import-to-db. Deletes existing rows for the destination "
            "website_id before importing regenerated CSVs."
        ),
    )
    parser.add_argument(
        "--database-url",
        default="",
        help=(
            "PostgreSQL connection string for import mode. "
            "If omitted, DATABASE_URL from the environment is used."
        ),
    )
    parser.add_argument(
        "--psql-command",
        default="psql",
        help="psql executable to use for --import-to-db. Defaults to 'psql'.",
    )
    parser.add_argument(
        "--azure-postgres-resource-group",
        default="",
        help=(
            "Optional Azure resource group for the PostgreSQL flexible server. "
            "Required when using --azure-firewall-client-ip."
        ),
    )
    parser.add_argument(
        "--azure-postgres-server",
        default="",
        help=(
            "Optional Azure PostgreSQL flexible server name. "
            "Required when using --azure-firewall-client-ip."
        ),
    )
    parser.add_argument(
        "--azure-firewall-client-ip",
        default="",
        help=(
            "Optional public IPv4 address to allow through the Azure PostgreSQL firewall "
            "before importing. When set, the script runs "
            "`az postgres flexible-server firewall-rule create` for that IP."
        ),
    )
    parser.add_argument(
        "--azure-firewall-rule-name",
        default="umami-import-client",
        help=(
            "Firewall rule name to use with --azure-firewall-client-ip. "
            "Defaults to 'umami-import-client'."
        ),
    )
    return parser.parse_args()


def main() -> int:
    try:
        args = parse_args()
        website_id = validate_uuid(args.website_id, "--website-id")
        shift_timezone = parse_shift_timezone(args.shift_timezone)
        output_dir = Path(args.output_dir).expanduser().resolve()
        firewall_client_ip = parse_optional_ipv4(
            args.azure_firewall_client_ip,
            "--azure-firewall-client-ip",
        )

        validate_azure_firewall_args(
            resource_group=args.azure_postgres_resource_group,
            server_name=args.azure_postgres_server,
            client_ip=firewall_client_ip,
        )

        export = load_export(Path(args.input).expanduser().resolve())
        result = transform_export(export, website_id, shift_timezone, output_dir)
        write_output_files(result)
        print_summary(result, shift_timezone)

        if firewall_client_ip is not None:
            ensure_azure_postgres_firewall_rule(
                resource_group=args.azure_postgres_resource_group,
                server_name=args.azure_postgres_server,
                client_ip=firewall_client_ip,
                rule_name=args.azure_firewall_rule_name,
            )

        if args.import_to_db:
            database_url = (args.database_url or os.environ.get("DATABASE_URL", "")).strip()
            if not database_url:
                raise UserError(
                    "--import-to-db requires --database-url or DATABASE_URL in the environment."
                )
            import_tables_with_psql(
                database_url=database_url,
                psql_command=args.psql_command,
                tables=result.tables,
                website_id=website_id,
                replace_website_data=args.replace_website_data,
            )
        elif args.replace_website_data:
            raise UserError("--replace-website-data requires --import-to-db.")

        return 0
    except UserError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1


def validate_uuid(value: str, label: str) -> str:
    try:
        return str(uuid.UUID(value))
    except ValueError as exc:
        raise UserError(f"{label} must be a valid UUID: {value}") from exc


def parse_shift_timezone(value: str | None) -> ZoneInfo | None:
    if not value:
        return None

    try:
        return ZoneInfo(value)
    except ZoneInfoNotFoundError as exc:
        raise UserError(f"Unknown timezone: {value}") from exc


def parse_optional_ipv4(value: str | None, label: str) -> str | None:
    normalized = (value or "").strip()
    if not normalized:
        return None

    try:
        parsed = ipaddress.ip_address(normalized)
    except ValueError as exc:
        raise UserError(f"{label} must be a valid IP address: {normalized}") from exc

    if parsed.version != 4:
        raise UserError(f"{label} must be an IPv4 address: {normalized}")

    return str(parsed)


def validate_azure_firewall_args(
    resource_group: str,
    server_name: str,
    client_ip: str | None,
) -> None:
    if client_ip is None:
        if resource_group or server_name:
            raise UserError(
                "--azure-postgres-resource-group and --azure-postgres-server require "
                "--azure-firewall-client-ip."
            )
        return

    if not resource_group:
        raise UserError(
            "--azure-firewall-client-ip requires --azure-postgres-resource-group."
        )

    if not server_name:
        raise UserError(
            "--azure-firewall-client-ip requires --azure-postgres-server."
        )


def ensure_azure_postgres_firewall_rule(
    resource_group: str,
    server_name: str,
    client_ip: str,
    rule_name: str,
) -> None:
    az_path = shutil.which("az")
    if az_path is None:
        raise UserError(
            "Azure CLI not found. Install `az` or omit --azure-firewall-client-ip."
        )

    print("")
    print(
        "Opening Azure PostgreSQL firewall rule "
        f"{rule_name!r} for {client_ip} on server {server_name}..."
    )

    try:
        subprocess.run(
            [
                az_path,
                "postgres",
                "flexible-server",
                "firewall-rule",
                "create",
                "--resource-group",
                resource_group,
                "--server-name",
                server_name,
                "--name",
                rule_name,
                "--start-ip-address",
                client_ip,
                "--end-ip-address",
                client_ip,
                "--output",
                "none",
            ],
            check=True,
        )
    except subprocess.CalledProcessError as exc:
        raise UserError(
            "Failed to create or update the Azure PostgreSQL firewall rule."
        ) from exc


def load_export(input_path: Path) -> LoadedExport:
    if not input_path.exists():
        raise UserError(f"Input path does not exist: {input_path}")

    if input_path.is_dir():
        return LoadedExport(
            website_event_rows=read_csv_rows_from_directory(input_path, "website_event.csv", True),
            event_data_rows=read_csv_rows_from_directory(input_path, "event_data.csv", False),
            session_data_rows=read_csv_rows_from_directory(input_path, "session_data.csv", False),
        )

    if zipfile.is_zipfile(input_path):
        return LoadedExport(
            website_event_rows=read_csv_rows_from_zip(input_path, "website_event.csv", True),
            event_data_rows=read_csv_rows_from_zip(input_path, "event_data.csv", False),
            session_data_rows=read_csv_rows_from_zip(input_path, "session_data.csv", False),
        )

    raise UserError(
        f"Unsupported input path. Expected a directory or zip export, got: {input_path}"
    )


def read_csv_rows_from_directory(
    directory: Path, basename: str, required: bool
) -> list[dict[str, Any]]:
    matches = [path for path in directory.rglob(basename) if path.is_file()]
    if not matches:
        if required:
            raise UserError(f"Required export file not found: {basename}")
        return []
    if len(matches) > 1:
        raise UserError(
            f"Found multiple {basename} files under {directory}. Use a directory containing only one export."
        )

    return read_csv_rows(matches[0].read_text(encoding="utf-8-sig"), basename)


def read_csv_rows_from_zip(
    zip_path: Path, basename: str, required: bool
) -> list[dict[str, Any]]:
    with zipfile.ZipFile(zip_path) as archive:
        matches = [
            member
            for member in archive.namelist()
            if PurePosixPath(member).name == basename and not member.endswith("/")
        ]
        if not matches:
            if required:
                raise UserError(f"Required export file not found in zip: {basename}")
            return []
        if len(matches) > 1:
            raise UserError(
                f"Found multiple {basename} files in {zip_path}. Provide a zip containing only one export."
            )

        with archive.open(matches[0], "r") as handle:
            return read_csv_rows(handle.read().decode("utf-8-sig"), basename)


def read_csv_rows(content: str, label: str) -> list[dict[str, Any]]:
    reader = csv.DictReader(io.StringIO(content))
    if reader.fieldnames is None:
        raise UserError(f"{label} is missing a header row.")

    rows: list[dict[str, Any]] = []
    for row in reader:
        if None in row:
            raise UserError(
                f"{label} row {reader.line_num} has more columns than the header row."
            )
        rows.append({key: normalize_value(value) for key, value in row.items()})
    return rows


def normalize_value(value: str | None) -> str | None:
    if value is None:
        return None
    if value == NULL_TOKEN:
        return None
    return value


def transform_export(
    export: LoadedExport,
    website_id: str,
    shift_timezone: ZoneInfo | None,
    output_dir: Path,
) -> TransformResult:
    ensure_required_columns(
        "website_event.csv",
        export.website_event_rows,
        WEBSITE_EVENT_REQUIRED_COLUMNS,
    )

    website_events, duplicate_event_count = build_website_event_rows(
        export.website_event_rows,
        website_id,
        shift_timezone,
    )
    sessions = build_session_rows(export.website_event_rows, website_id, shift_timezone)
    session_data = build_session_data_rows(export.session_data_rows, website_id, shift_timezone)
    event_data, unmatched_event_data = build_event_data_rows(
        export.event_data_rows,
        website_events,
        website_id,
        shift_timezone,
    )

    tables = [
        TableOutput(
            name="session",
            columns=SESSION_OUTPUT_COLUMNS,
            rows=sessions,
            path=output_dir / "session_import.csv",
        ),
        TableOutput(
            name="website_event",
            columns=WEBSITE_EVENT_OUTPUT_COLUMNS,
            rows=website_events,
            path=output_dir / "website_event_import.csv",
        ),
        TableOutput(
            name="session_data",
            columns=SESSION_DATA_OUTPUT_COLUMNS,
            rows=session_data,
            path=output_dir / "session_data_import.csv",
        ),
        TableOutput(
            name="event_data",
            columns=EVENT_DATA_OUTPUT_COLUMNS,
            rows=event_data,
            path=output_dir / "event_data_import.csv",
        ),
    ]

    if unmatched_event_data:
        tables.append(
            TableOutput(
                name="event_data_unmatched_report",
                columns=UNMATCHED_EVENT_DATA_COLUMNS,
                rows=unmatched_event_data,
                path=output_dir / "event_data_unmatched.csv",
            )
        )

    return TransformResult(
        tables=tables,
        website_event_source_count=len(export.website_event_rows),
        website_event_deduped_count=len(website_events),
        duplicate_event_count=duplicate_event_count,
        unmatched_event_data_rows=unmatched_event_data,
        matched_event_data_count=len(event_data),
    )


def ensure_required_columns(
    label: str, rows: list[dict[str, Any]], required_columns: set[str]
) -> None:
    if not rows:
        raise UserError(f"{label} contains no data rows.")

    available = set(rows[0].keys())
    missing = sorted(required_columns - available)
    if missing:
        raise UserError(f"{label} is missing required columns: {', '.join(missing)}")


def build_website_event_rows(
    source_rows: list[dict[str, Any]],
    website_id: str,
    shift_timezone: ZoneInfo | None,
) -> tuple[list[dict[str, Any]], int]:
    deduped_rows: OrderedDict[str, dict[str, Any]] = OrderedDict()
    duplicates = 0

    for row in source_rows:
        event_id = require_value(row, "event_id", "website_event.csv")
        if event_id in deduped_rows:
            duplicates += 1
            continue

        created_at = shift_datetime_value(
            require_value(row, "created_at", "website_event.csv"),
            shift_timezone,
        )
        session_id = require_value(row, "session_id", "website_event.csv")
        visit_id = row.get("visit_id") or derive_visit_id(session_id, created_at)

        deduped_rows[event_id] = {
            "event_id": event_id,
            "website_id": website_id,
            "session_id": session_id,
            "visit_id": visit_id,
            "created_at": created_at,
            "url_path": require_value(row, "url_path", "website_event.csv"),
            "url_query": row.get("url_query"),
            "utm_source": row.get("utm_source"),
            "utm_medium": row.get("utm_medium"),
            "utm_campaign": row.get("utm_campaign"),
            "utm_content": row.get("utm_content"),
            "utm_term": row.get("utm_term"),
            "referrer_path": row.get("referrer_path"),
            "referrer_query": row.get("referrer_query"),
            "referrer_domain": row.get("referrer_domain"),
            "page_title": row.get("page_title"),
            "gclid": row.get("gclid"),
            "fbclid": row.get("fbclid"),
            "msclkid": row.get("msclkid"),
            "ttclid": row.get("ttclid"),
            "li_fat_id": row.get("li_fat_id"),
            "twclid": row.get("twclid"),
            "event_type": row.get("event_type") or "1",
            "event_name": row.get("event_name"),
            "tag": row.get("tag"),
            "hostname": row.get("hostname"),
            "lcp": row.get("lcp"),
            "inp": row.get("inp"),
            "cls": row.get("cls"),
            "fcp": row.get("fcp"),
            "ttfb": row.get("ttfb"),
        }

    return list(deduped_rows.values()), duplicates


def build_session_rows(
    source_rows: list[dict[str, Any]],
    website_id: str,
    shift_timezone: ZoneInfo | None,
) -> list[dict[str, Any]]:
    sessions: OrderedDict[str, dict[str, Any]] = OrderedDict()

    for row in source_rows:
        session_id = require_value(row, "session_id", "website_event.csv")
        created_at = shift_datetime_value(
            require_value(row, "created_at", "website_event.csv"),
            shift_timezone,
        )

        current = sessions.get(session_id)
        if current is None:
            sessions[session_id] = {
                "session_id": session_id,
                "website_id": website_id,
                "browser": row.get("browser"),
                "os": row.get("os"),
                "device": row.get("device"),
                "screen": row.get("screen"),
                "language": row.get("language"),
                "country": row.get("country"),
                "region": row.get("region") or row.get("subdivision1"),
                "city": row.get("city"),
                "distinct_id": row.get("distinct_id"),
                "created_at": created_at,
            }
            continue

        for key in [
            "browser",
            "os",
            "device",
            "screen",
            "language",
            "country",
            "region",
            "city",
            "distinct_id",
        ]:
            if current.get(key):
                continue
            if key == "region":
                value = row.get("region") or row.get("subdivision1")
            else:
                value = row.get(key)
            if value:
                current[key] = value

        if created_at < current["created_at"]:
            current["created_at"] = created_at

    return list(sessions.values())


def build_session_data_rows(
    source_rows: list[dict[str, Any]],
    website_id: str,
    shift_timezone: ZoneInfo | None,
) -> list[dict[str, Any]]:
    if not source_rows:
        return []

    ensure_required_columns(
        "session_data.csv",
        source_rows,
        {"session_id", "data_key", "data_type", "created_at"},
    )

    rows: list[dict[str, Any]] = []
    for row in source_rows:
        rows.append(
            {
                "session_data_id": str(uuid.uuid4()),
                "website_id": website_id,
                "session_id": require_value(row, "session_id", "session_data.csv"),
                "data_key": require_value(row, "data_key", "session_data.csv"),
                "string_value": row.get("string_value"),
                "number_value": row.get("number_value"),
                "date_value": shift_optional_datetime_value(
                    row.get("date_value"),
                    shift_timezone,
                ),
                "data_type": require_value(row, "data_type", "session_data.csv"),
                "distinct_id": row.get("distinct_id"),
                "created_at": shift_datetime_value(
                    require_value(row, "created_at", "session_data.csv"),
                    shift_timezone,
                ),
            }
        )

    return rows


def build_event_data_rows(
    source_rows: list[dict[str, Any]],
    website_events: list[dict[str, Any]],
    website_id: str,
    shift_timezone: ZoneInfo | None,
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    if not source_rows:
        return [], []

    ensure_required_columns(
        "event_data.csv",
        source_rows,
        {"event_id", "data_key", "data_type", "created_at"},
    )

    event_id_index = {row["event_id"]: row["event_id"] for row in website_events}
    created_at_index = build_unique_index(website_events, ["created_at"])
    created_at_session_url_index = build_unique_index(
        website_events,
        ["created_at", "session_id", "url_path"],
    )
    created_at_session_url_name_index = build_unique_index(
        website_events,
        ["created_at", "session_id", "url_path", "event_name"],
    )

    matched_rows: list[dict[str, Any]] = []
    unmatched_rows: list[dict[str, Any]] = []

    for row in source_rows:
        created_at = shift_datetime_value(
            require_value(row, "created_at", "event_data.csv"),
            shift_timezone,
        )
        website_event_id, match_reason = match_event_data_row(
            row=row,
            created_at=created_at,
            event_id_index=event_id_index,
            created_at_index=created_at_index,
            created_at_session_url_index=created_at_session_url_index,
            created_at_session_url_name_index=created_at_session_url_name_index,
        )

        if website_event_id is None:
            unmatched_rows.append(
                {
                    "website_id": website_id,
                    "session_id": row.get("session_id"),
                    "event_id": row.get("event_id"),
                    "url_path": row.get("url_path"),
                    "event_name": row.get("event_name"),
                    "data_key": row.get("data_key"),
                    "string_value": row.get("string_value"),
                    "number_value": row.get("number_value"),
                    "date_value": shift_optional_datetime_value(
                        row.get("date_value"),
                        shift_timezone,
                    ),
                    "data_type": row.get("data_type"),
                    "created_at": created_at,
                    "match_reason": match_reason,
                }
            )
            continue

        matched_rows.append(
            {
                "event_data_id": str(uuid.uuid4()),
                "website_id": website_id,
                "website_event_id": website_event_id,
                "data_key": require_value(row, "data_key", "event_data.csv"),
                "string_value": row.get("string_value"),
                "number_value": row.get("number_value"),
                "date_value": shift_optional_datetime_value(
                    row.get("date_value"),
                    shift_timezone,
                ),
                "data_type": require_value(row, "data_type", "event_data.csv"),
                "created_at": created_at,
            }
        )

    return matched_rows, unmatched_rows


def match_event_data_row(
    row: dict[str, Any],
    created_at: str,
    event_id_index: dict[str, str],
    created_at_index: dict[tuple[Any, ...], str],
    created_at_session_url_index: dict[tuple[Any, ...], str],
    created_at_session_url_name_index: dict[tuple[Any, ...], str],
) -> tuple[str | None, str]:
    event_id = row.get("event_id")
    if event_id and event_id in event_id_index:
        return event_id_index[event_id], "matched on event_id"

    lookup_key = (
        created_at,
        row.get("session_id"),
        row.get("url_path"),
        row.get("event_name"),
    )
    if lookup_key in created_at_session_url_name_index:
        return created_at_session_url_name_index[lookup_key], "matched on created_at+session_id+url_path+event_name"

    lookup_key = (
        created_at,
        row.get("session_id"),
        row.get("url_path"),
    )
    if lookup_key in created_at_session_url_index:
        return created_at_session_url_index[lookup_key], "matched on created_at+session_id+url_path"

    lookup_key = (created_at,)
    if lookup_key in created_at_index:
        return created_at_index[lookup_key], "matched on unique created_at"

    return None, "no unique website_event match found"


def build_unique_index(
    rows: list[dict[str, Any]],
    columns: list[str],
) -> dict[tuple[Any, ...], str]:
    grouped: dict[tuple[Any, ...], list[str]] = defaultdict(list)
    for row in rows:
        key = tuple(row.get(column) for column in columns)
        if any(value in (None, "") for value in key):
            continue
        grouped[key].append(row["event_id"])

    return {key: values[0] for key, values in grouped.items() if len(values) == 1}


def require_value(row: dict[str, Any], key: str, label: str) -> str:
    value = row.get(key)
    if value in (None, ""):
        raise UserError(f"{label} row is missing required value for {key}.")
    return str(value)


def derive_visit_id(session_id: str, created_at: str) -> str:
    created_at_hour = parse_datetime_string(created_at).replace(
        minute=0,
        second=0,
        microsecond=0,
    )
    seed = f"{session_id}:{created_at_hour.strftime(DATE_TIME_FORMAT)}"
    return str(uuid.uuid5(VISIT_ID_NAMESPACE, seed))


def shift_datetime_value(value: str, shift_timezone: ZoneInfo | None) -> str:
    parsed = parse_datetime_string(value).replace(tzinfo=timezone.utc)
    if shift_timezone is None:
        return parsed.strftime(DATE_TIME_FORMAT)

    shifted = parsed.astimezone(shift_timezone)
    return shifted.strftime(DATE_TIME_FORMAT)


def shift_optional_datetime_value(
    value: str | None, shift_timezone: ZoneInfo | None
) -> str | None:
    if value in (None, ""):
        return value
    return shift_datetime_value(value, shift_timezone)


def parse_datetime_string(value: str) -> datetime:
    for date_time_format in SUPPORTED_DATE_TIME_FORMATS:
        try:
            return datetime.strptime(value, date_time_format)
        except ValueError:
            continue

    raise UserError(
        "Unsupported datetime value "
        f"{value!r}. Expected one of: {', '.join(SUPPORTED_DATE_TIME_FORMATS)}."
    )


def write_output_files(result: TransformResult) -> None:
    for table in result.tables:
        table.path.parent.mkdir(parents=True, exist_ok=True)
        with table.path.open("w", encoding="utf-8", newline="") as handle:
            writer = csv.DictWriter(handle, fieldnames=table.columns)
            writer.writeheader()
            for row in table.rows:
                writer.writerow(row)


def print_summary(result: TransformResult, shift_timezone: ZoneInfo | None) -> None:
    generated_tables = [table for table in result.tables if table.name != "event_data_unmatched_report"]
    print("Generated import files:")
    for table in generated_tables:
        print(f"- {table.path}: {len(table.rows)} row(s)")

    print("")
    print(f"website_event source rows: {result.website_event_source_count}")
    print(f"website_event imported rows: {result.website_event_deduped_count}")
    print(f"duplicate website_event rows skipped: {result.duplicate_event_count}")
    print(f"event_data matched rows: {result.matched_event_data_count}")
    print(f"event_data unmatched rows: {len(result.unmatched_event_data_rows)}")

    if result.unmatched_event_data_rows:
        unmatched_report = next(
            table.path
            for table in result.tables
            if table.name == "event_data_unmatched_report"
        )
        print(f"unmatched event_data report: {unmatched_report}")

    if shift_timezone is not None:
        print(f"timestamp shift applied: UTC -> {shift_timezone.key}")


def import_tables_with_psql(
    database_url: str,
    psql_command: str,
    tables: list[TableOutput],
    website_id: str,
    replace_website_data: bool,
) -> None:
    psql_path = shutil.which(psql_command)
    if psql_path is None:
        raise UserError(f"psql executable not found: {psql_command}")

    importable_tables = [
        table
        for table in tables
        if table.name in {"session", "website_event", "session_data", "event_data"}
    ]

    commands = ["BEGIN;"]
    if replace_website_data:
        escaped_website_id = website_id.replace("'", "''")
        commands.extend(
            [
                f"DELETE FROM event_data WHERE website_id = '{escaped_website_id}';",
                f"DELETE FROM session_data WHERE website_id = '{escaped_website_id}';",
                f"DELETE FROM website_event WHERE website_id = '{escaped_website_id}';",
                f"DELETE FROM session WHERE website_id = '{escaped_website_id}';",
            ]
        )
    for table in importable_tables:
        if not table.rows:
            continue

        columns_sql = ", ".join(f'"{column}"' for column in table.columns)
        escaped_path = str(table.path.resolve()).replace("\\", "\\\\").replace("'", "''")
        commands.append(
            f'\\copy "{table.name}" ({columns_sql}) FROM \'{escaped_path}\' WITH (FORMAT csv, HEADER true);'
        )
    commands.append("COMMIT;")

    print("")
    print("Running PostgreSQL import with psql...")
    if replace_website_data:
        print(f"Replacing existing rows for website_id {website_id} before import...")
    try:
        subprocess.run(
            [psql_path, database_url, "-X", "-v", "ON_ERROR_STOP=1"],
            input="\n".join(commands) + "\n",
            text=True,
            check=True,
        )
    except subprocess.CalledProcessError as exc:
        raise UserError(f"psql import failed with exit code {exc.returncode}.") from exc


if __name__ == "__main__":
    raise SystemExit(main())
