"""Generate the fictional Kestrel Point Group workforce data.

Kestrel Point Group is an invented multi-site employer: three locations, each with departments that staff
hourly and salaried people. The same shape fits a growing business, a multi-site service company, a clinic
group, a recreation or sports facility, or a community organization; only the labels change
(Labels in src/WorkforceSync/appsettings.json).

Three systems, the way most employers run them, each owning part of the picture:
  HRIS               who works here: employee number, position, department and location, approved pay rate
  payroll provider   who gets paid: its own worker ids (linked to the HRIS by employee number), timecards, pay runs
  finance system     what was booked: the general ledger, plus finance's cost center map and position budget
Everything here is invented. The shapes match what these systems export in real life, so moving to a
client's data means pointing the sync at their APIs and files, not rebuilding (docs/decisions.md).

Outputs
  data/hris/employees.json        what the mock HRIS API serves at /hris/v1/employees
  data/payroll/workers.json       the payroll provider's worker records (/payroll/v1/workers)
  data/payroll/timecards.json     weekly timecards for hourly staff
  data/payroll/pay_runs.json      13 biweekly pay runs, paid 2026-05-15 to 2026-10-30
  data/payroll/pay_lines.json     earnings lines per worker per pay run (REG, OT, SAL)
  data/finance/cost_centers.csv the finance map: cost center to department and site
  data/finance/position_budget.csv budgeted positions (for vacancy and utilization)
  data/finance/gl_labor.csv     payroll journals as posted in the general ledger
  data/expected.json            the planted findings, computed here independently of the SQL

Planted on purpose (and nowhere else):
  1. Payroll-to-ledger variance: the 2026-09-18 journal posted Care Services, Lakeside wages 1,240.00 low.
  2. Unmapped cost center: Mobile Services, Downtown (MOB-DTN) opened in the HRIS in August; finance has not mapped it.
  3. Overtime spike: Client Services, North ran three Service Associate seats short through the busy season (May to July 19).
  4. HRIS accuracy: a Front Desk Associate at North was paid for a week after their termination date.
  5. One bad timecard row (negative hours) that must be rejected with a reason, never loaded.
  6. HRIS and payroll out of step, the everyday kind:
     - a new hire active in the HRIS who is not set up in payroll yet;
     - a temporary worker paid in payroll with no HRIS record (no employee number);
     - an approved raise in the HRIS that payroll is not paying yet (rate mismatch).

Usage
  python3 scripts/generate_sample_data.py           write the files
  python3 scripts/generate_sample_data.py --check   regenerate in memory and confirm the files match byte for byte
"""
from __future__ import annotations

import argparse
import csv
import io
import json
import random
import sys
from dataclasses import dataclass, field
from datetime import date, timedelta
from decimal import ROUND_HALF_UP, Decimal
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SEED = 20261114
CENT = Decimal("0.01")

WINDOW_START = date(2026, 4, 26)          # first pay period starts (a Sunday)
PAY_RUNS = 13                             # biweekly, last pay date 2026-10-30
EXPORT_DATE = date(2026, 10, 31)

SITES = [("NOR", "North"), ("LAK", "Lakeside"), ("DTN", "Downtown")]
DEPARTMENTS = {
    "SVC": "Client Services",
    "CAR": "Care Services",
    "GST": "Guest Experience",
    "SEA": "Seasonal Operations",
    "ADM": "Location Administration",
    "MOB": "Mobile Services",
}
SEASONAL_SITES = {"NOR", "LAK"}
SEASON_FROM, SEASON_TO = date(2026, 6, 1), date(2026, 8, 14)

# (title, pay type, headcount per site, hourly rate or annual salary, budgeted FTE, usual weekly hours)
TEMPLATES = {
    "SVC": [("Client Services Manager", "Salary", 1, 52000, 1.0, 40),
            ("Service Associate", "Hourly", {"NOR": 8, "LAK": 6, "DTN": 6}, 15.50, 0.6, 24),
            ("Service Specialist", "Hourly", 4, 17.00, 0.3, 12)],
    "CAR": [("Care Services Manager", "Salary", 1, 50000, 1.0, 40),
            ("Care Associate", "Hourly", 6, 15.00, 0.7, 28)],
    "GST": [("Guest Experience Manager", "Salary", 1, 50000, 1.0, 40),
            ("Instructor", "Hourly", 4, 22.00, 0.4, 16),
            ("Front Desk Associate", "Hourly", 4, 14.50, 0.6, 24)],
    "SEA": [("Seasonal Operations Lead", "Salary", 1, 48000, 1.0, 40),
            ("Seasonal Associate", "Hourly", 10, 14.00, 0.95, 38)],
    "ADM": [("General Manager", "Salary", 1, 85000, 1.0, 40),
            ("Facilities Technician", "Hourly", 2, 21.00, 1.0, 40),
            ("Office Coordinator", "Salary", 1, 42000, 1.0, 40)],
}

# Turnover and vacancies: position id -> list of (hire date, termination date or None) for each holder.
# Any position not listed has one long-tenured holder for the whole window.
SPIKE_WEEKS = (date(2026, 5, 30), date(2026, 7, 18))   # week-ending range of the North busy-season overtime
VARIANCE_PAY_DATE, VARIANCE_CC, VARIANCE_AMOUNT = date(2026, 9, 18), "CAR-LAK", Decimal("1240.00")
LATE_PAY_POSITION, LATE_PAY_WEEK, LATE_PAY_HOURS = "P-GST-NOR-09", date(2026, 8, 22), Decimal("16.00")
BAD_ROW_POSITION, BAD_ROW_WEEK = "P-CAR-NOR-02", date(2026, 9, 12)
RAISE_POSITION, HRIS_RATE = "P-CAR-DTN-03", Decimal("15.75")          # payroll still pays the budget rate, 15.00
NEW_HIRE = ("E1200", "Marlow", "Keene", "P-GST-DTN-09", date(2026, 10, 19))   # in the HRIS, not in payroll yet
TEMP_WORKER = ("W49001", "Sasha", "Okafor", "ADM-LAK", Decimal("21.00"),
               [date(2026, 9, 5), date(2026, 9, 12), date(2026, 9, 19), date(2026, 9, 26)], Decimal("32.00"))

FIRST = ["Avery", "Jordan", "Riley", "Morgan", "Casey", "Taylor", "Jamie", "Quinn", "Rowan", "Skyler", "Emerson",
         "Hayden", "Parker", "Reese", "Sawyer", "Dakota", "Elliot", "Finley", "Harper", "Kendall", "Logan", "Marley",
         "Noel", "Peyton", "Sage", "Tatum", "Blair", "Cameron", "Drew", "Ellis", "Frankie", "Gray", "Jesse", "Kai",
         "Lane", "Micah", "Nico", "Oakley", "Phoenix", "Remy", "Shay", "Toby", "Val", "Wren", "Zion", "Arden", "Bowie"]
LAST = ["Alder", "Brooks", "Calder", "Dawson", "Ellery", "Fenwick", "Garland", "Hollis", "Irving", "Jansen", "Keller",
        "Lowry", "Marsh", "Norwood", "Oakes", "Pryor", "Quill", "Rhodes", "Sutton", "Thorne", "Underhill", "Vance",
        "Whitley", "Yardley", "Ashby", "Barlow", "Corbin", "Dillard", "Easton", "Fairfax", "Gentry", "Hale", "Ingram"]


def money(value: Decimal | float | int) -> Decimal:
    return Decimal(str(value)).quantize(CENT, rounding=ROUND_HALF_UP)


def quarter(value: float) -> Decimal:
    return (Decimal(str(round(value * 4))) / 4).quantize(CENT)


@dataclass
class Position:
    position_id: str
    cost_center: str
    title: str
    pay_type: str
    rate: Decimal
    fte: Decimal
    weekly_hours: int
    effective_from: date
    effective_to: date | None
    budgeted: bool = True


@dataclass
class Employee:
    employee_id: str
    first_name: str
    last_name: str
    position: Position
    hire_date: date
    termination_date: date | None
    hours: dict = field(default_factory=dict)   # week ending -> total hours
    in_hris: bool = True
    in_payroll: bool = True

    @property
    def worker_id(self) -> str:
        """The payroll provider's own id. Linked back to the HRIS only through the employee number."""
        return f"W{40000 + int(self.employee_id[1:])}" if self.employee_id.startswith("E") else self.employee_id


def build_positions() -> list[Position]:
    positions: list[Position] = []
    for dept, templates in TEMPLATES.items():
        for site, _ in SITES:
            if dept == "SEA" and site not in SEASONAL_SITES:
                continue
            for title, pay_type, count, rate, fte, weekly in templates:
                n = count[site] if isinstance(count, dict) else count
                seasonal = title == "Seasonal Associate"
                for i in range(1, n + 1):
                    # Numbered within the cost center so ids stay readable: P-SVC-NOR-06
                    seq = sum(1 for p in positions if p.cost_center == f"{dept}-{site}") + 1
                    positions.append(Position(
                        position_id=f"P-{dept}-{site}-{seq:02d}", cost_center=f"{dept}-{site}", title=title,
                        pay_type=pay_type, rate=money(rate), fte=Decimal(str(fte)), weekly_hours=weekly,
                        effective_from=SEASON_FROM if seasonal else date(2026, 1, 1),
                        effective_to=SEASON_TO if seasonal else None))
    # Opened in the HRIS in August. Not in the finance budget or cost center map: the planted gap.
    for i in (1, 2):
        positions.append(Position(f"P-MOB-DTN-{i:02d}", "MOB-DTN", "Mobile Services Coordinator", "Hourly",
                                  money(18.00), Decimal("0.75"), 30, date(2026, 8, 3), None, budgeted=False))
    return positions


def holders_for(position: Position, rng: random.Random) -> list[tuple[date, date | None]]:
    pid = position.position_id
    tenured = date(2019, 1, 7) + timedelta(days=rng.randrange(0, 2600))
    tenured = min(tenured, date(2026, 3, 30))
    if position.title == "Seasonal Associate":
        if pid == "P-SEA-LAK-11":                      # tenth seasonal seat at Lakeside: never filled
            return []
        return [(date(2026, 6, 1), date(2026, 8, 14))]
    if position.cost_center == "MOB-DTN":
        return [(date(2026, 8, 3), None)]
    planted = {
        # Three North Service Associate seats open from May 1 until new hires start July 20.
        "P-SVC-NOR-07": [(tenured, date(2026, 5, 1)), (date(2026, 7, 20), None)],
        "P-SVC-NOR-08": [(tenured, date(2026, 5, 1)), (date(2026, 7, 20), None)],
        "P-SVC-NOR-09": [(tenured, date(2026, 5, 1)), (date(2026, 7, 20), None)],
        "P-CAR-DTN-04": [(tenured, date(2026, 7, 3)), (date(2026, 8, 17), None)],
        "P-GST-LAK-07": [(tenured, date(2026, 6, 19)), (date(2026, 7, 27), None)],
        LATE_PAY_POSITION: [(tenured, date(2026, 8, 14)), (date(2026, 9, 14), None)],
        "P-SVC-DTN-11": [],                             # a Service Specialist seat open all season
        "P-GST-DTN-09": [(tenured, date(2026, 10, 2))], # front desk seat; the replacement starts Oct 19 (NEW_HIRE)
    }
    return planted.get(pid, [(tenured, None)])


def week_endings() -> list[date]:
    first = WINDOW_START + timedelta(days=6)
    return [first + timedelta(weeks=i) for i in range(PAY_RUNS * 2)]


def active_days(start: date, end: date, hire: date, term: date | None) -> int:
    lo = max(start, hire)
    hi = min(end, term) if term else end
    return max(0, (hi - lo).days + 1)


def generate() -> dict[str, str]:
    rng = random.Random(SEED)
    positions = build_positions()
    names_used: set[tuple[str, str]] = set()
    employees: list[Employee] = []
    next_id = 1001
    for position in positions:
        for hire, term in holders_for(position, rng):
            while True:
                name = (rng.choice(FIRST), rng.choice(LAST))
                if name not in names_used:
                    names_used.add(name)
                    break
            employees.append(Employee(f"E{next_id}", name[0], name[1], position, hire, term))
            next_id += 1
    by_position = {p.position_id: p for p in positions}
    eid, first, last, pid, hired = NEW_HIRE
    employees.append(Employee(eid, first, last, by_position[pid], hired, None, in_payroll=False))
    wid, first, last, cc, rate, weeks_worked, weekly = TEMP_WORKER
    temp_position = Position("P-TEMP", cc, "Facilities Technician (temporary)", "Hourly", rate, Decimal("0.8"), 32,
                             weeks_worked[0], weeks_worked[-1], budgeted=False)
    temp = Employee(wid, first, last, temp_position, weeks_worked[0] - timedelta(days=6), weeks_worked[-1], in_hris=False)
    employees.append(temp)

    weeks = week_endings()
    timesheets = []
    for emp in employees:
        pos = emp.position
        if pos.pay_type != "Hourly" or not emp.in_payroll or not emp.in_hris:
            continue
        associate_rank = int(pos.position_id[-2:]) if pos.cost_center == "SVC-NOR" and pos.title == "Service Associate" else 0
        for week_end in weeks:
            week_start = week_end - timedelta(days=6)
            days = active_days(week_start, week_end, emp.hire_date, emp.termination_date)
            hours = Decimal("0")
            if days:
                base = pos.weekly_hours * rng.uniform(0.85, 1.15)
                if 2 <= associate_rank <= 4 and SPIKE_WEEKS[0] <= week_end <= SPIKE_WEEKS[1]:
                    base = rng.uniform(49, 55)           # the three senior associates cover the open seats
                elif 2 <= associate_rank <= 4 and week_end > SPIKE_WEEKS[1]:
                    base = rng.uniform(32, 44)           # after the hires: longer weeks now and then, not none
                hours = quarter(base * days / 7)
            if pos.position_id == LATE_PAY_POSITION and week_end == LATE_PAY_WEEK and emp.termination_date:
                hours = LATE_PAY_HOURS                   # keyed after the termination date
            if hours <= 0:
                continue
            emp.hours[week_end] = hours
            regular = min(hours, Decimal("40.00"))
            timesheets.append({
                "timesheetId": f"TS-{emp.worker_id}-{week_end:%Y%m%d}",
                "workerId": emp.worker_id,
                "weekEnding": week_end.isoformat(),
                "costCenter": pos.cost_center,
                "regularHours": float(regular),
                "overtimeHours": float(hours - regular),
                "approved": True,
            })
    # The temporary worker exists only in payroll: fixed hours, no random draws, so nothing else shifts.
    for week_end in TEMP_WORKER[5]:
        temp.hours[week_end] = TEMP_WORKER[6]
        timesheets.append({"timesheetId": f"TS-{temp.worker_id}-{week_end:%Y%m%d}", "workerId": temp.worker_id,
                           "weekEnding": week_end.isoformat(), "costCenter": temp.position.cost_center,
                           "regularHours": float(TEMP_WORKER[6]), "overtimeHours": 0.0, "approved": True})
    bad_holder = next(e for e in employees if e.position.position_id == BAD_ROW_POSITION)
    timesheets.append({
        "timesheetId": f"TS-{bad_holder.worker_id}-{BAD_ROW_WEEK:%Y%m%d}-ADJ",
        "workerId": bad_holder.worker_id,
        "weekEnding": BAD_ROW_WEEK.isoformat(),
        "costCenter": bad_holder.position.cost_center,
        "regularHours": -6.0,
        "overtimeHours": 0.0,
        "approved": False,
    })

    pay_runs, pay_lines = [], []
    for i in range(PAY_RUNS):
        start = WINDOW_START + timedelta(weeks=2 * i)
        end = start + timedelta(days=13)
        pay_date = end + timedelta(days=6)
        run_id = f"PR-2026-{10 + i:02d}"
        pay_runs.append({"payRunId": run_id, "periodStart": start.isoformat(), "periodEnd": end.isoformat(),
                         "payDate": pay_date.isoformat(), "status": "Paid"})
        for emp in (e for e in employees if e.in_payroll):
            pos = emp.position
            if pos.pay_type == "Salary":
                days = active_days(start, end, emp.hire_date, emp.termination_date)
                if not days:
                    continue
                share = Decimal(days) / Decimal(14)
                pay_lines.append(line(run_id, emp, "SAL", (Decimal(80) * share).quantize(CENT),
                                      money(pos.rate / 26 * share)))
                continue
            reg = ot = Decimal("0")
            for week_end in (start + timedelta(days=6), end):
                hours = emp.hours.get(week_end, Decimal("0"))
                reg += min(hours, Decimal("40"))
                ot += max(hours - Decimal("40"), Decimal("0"))
            if reg:
                pay_lines.append(line(run_id, emp, "REG", reg, money(reg * pos.rate)))
            if ot:
                pay_lines.append(line(run_id, emp, "OT", ot, money(ot * pos.rate * Decimal("1.5"))))

    gl_rows, expected = build_ledger(pay_runs, pay_lines, employees)

    def status(e: Employee) -> str:
        return "Terminated" if e.termination_date and e.termination_date < EXPORT_DATE else "Active"

    employees_json = [{
        "employeeId": e.employee_id, "firstName": e.first_name, "lastName": e.last_name,
        "positionId": e.position.position_id, "jobTitle": e.position.title, "costCenter": e.position.cost_center,
        "payType": e.position.pay_type,
        "payRate": float(HRIS_RATE if e.position.position_id == RAISE_POSITION and not e.termination_date else e.position.rate),
        "hireDate": e.hire_date.isoformat(),
        "terminationDate": e.termination_date.isoformat() if e.termination_date else None,
        "status": status(e),
        "updatedAt": f"{(e.termination_date or e.hire_date).isoformat()}T13:00:00Z",
    } for e in employees if e.in_hris]
    workers_json = [{
        "workerId": e.worker_id, "employeeNumber": e.employee_id if e.in_hris else None,
        "firstName": e.first_name, "lastName": e.last_name, "payType": e.position.pay_type,
        "payRate": float(e.position.rate), "homeCostCenter": e.position.cost_center,
        "hireDate": e.hire_date.isoformat(),
        "terminationDate": e.termination_date.isoformat() if e.termination_date else None,
        "status": status(e),
    } for e in employees if e.in_payroll]

    cost_centers = [("cost_center", "dept_code", "dept_name", "site_code", "site_name", "allocation_role")]
    for dept, pname in DEPARTMENTS.items():
        if dept == "MOB":
            continue
        for site, sname in SITES:
            if dept == "SEA" and site not in SEASONAL_SITES:
                continue
            cost_centers.append((f"{dept}-{site}", dept, pname, site, sname,
                                 "SHARED" if dept == "ADM" else "DIRECT"))

    budget = [("position_id", "cost_center", "job_title", "pay_type", "budgeted_fte", "budgeted_rate",
               "effective_from", "effective_to")]
    for p in positions:
        if p.budgeted:
            budget.append((p.position_id, p.cost_center, p.title, p.pay_type, f"{p.fte:.2f}", f"{p.rate:.2f}",
                           p.effective_from.isoformat(), p.effective_to.isoformat() if p.effective_to else ""))

    expected.update(planted_findings(employees, timesheets, pay_lines, positions))
    return {
        "data/hris/employees.json": dumps(employees_json),
        "data/payroll/workers.json": dumps(workers_json),
        "data/payroll/timecards.json": dumps(timesheets),
        "data/payroll/pay_runs.json": dumps(pay_runs),
        "data/payroll/pay_lines.json": dumps(pay_lines),
        "data/finance/cost_centers.csv": to_csv(cost_centers),
        "data/finance/position_budget.csv": to_csv(budget),
        "data/finance/gl_labor.csv": to_csv(gl_rows),
        "data/expected.json": dumps(expected),
    }


def line(run_id: str, emp: Employee, code: str, hours: Decimal, amount: Decimal) -> dict:
    return {"payLineId": f"{run_id}-{emp.worker_id}-{code}", "payRunId": run_id, "workerId": emp.worker_id,
            "costCenter": emp.position.cost_center, "earningCode": code, "hours": float(hours), "amount": float(amount)}


ACCOUNT = {"REG": "6010", "SAL": "6010", "OT": "6020"}


def build_ledger(pay_runs: list[dict], pay_lines: list[dict], employees: list[Employee]):
    rows = [("journal_id", "line_no", "posting_date", "account", "cost_center", "amount", "source", "source_ref", "memo")]
    total_payroll = Decimal("0")
    for run in pay_runs:
        sums: dict[tuple[str, str], Decimal] = {}
        for pl in (p for p in pay_lines if p["payRunId"] == run["payRunId"]):
            key = (ACCOUNT[pl["earningCode"]], pl["costCenter"])
            sums[key] = sums.get(key, Decimal("0")) + Decimal(str(pl["amount"]))
        for n, ((account, cc), amount) in enumerate(sorted(sums.items()), start=1):
            total_payroll += amount
            posted = amount
            if run["payDate"] == VARIANCE_PAY_DATE.isoformat() and cc == VARIANCE_CC and account == "6010":
                posted = amount - VARIANCE_AMOUNT
            memo = "Payroll overtime" if account == "6020" else "Payroll wages"
            rows.append((f"JE-{run['payRunId']}", n, run["payDate"], account, cc, f"{posted:.2f}", "PAYROLL",
                         run["payRunId"], f"{memo} {run['payRunId']}"))
    return rows, {"totalPayroll": f"{total_payroll:.2f}", "payRuns": len(pay_runs)}


def planted_findings(employees, timesheets, pay_lines, positions) -> dict:
    run_by_id = {}
    for i in range(PAY_RUNS):
        start = WINDOW_START + timedelta(weeks=2 * i)
        run_by_id[f"PR-2026-{10 + i:02d}"] = start
    variance_run = next(r for r, s in run_by_id.items() if s + timedelta(days=19) == VARIANCE_PAY_DATE)
    unmapped = sum(Decimal(str(p["amount"])) for p in pay_lines if p["costCenter"] == "MOB-DTN")

    # Overtime spike rule, written independently of the SQL: a cost center's overtime is more than
    # 10 percent of its hourly hours in a pay run, with at least 20 overtime hours.
    spikes = []
    for run_id in run_by_id:
        by_cc: dict[str, list[Decimal]] = {}
        for p in pay_lines:
            if p["payRunId"] != run_id or p["earningCode"] == "SAL":
                continue
            totals = by_cc.setdefault(p["costCenter"], [Decimal(0), Decimal(0)])
            totals[0] += Decimal(str(p["hours"]))
            if p["earningCode"] == "OT":
                totals[1] += Decimal(str(p["hours"]))
        for cc, (hours, ot) in sorted(by_cc.items()):
            if ot >= 20 and ot / hours > Decimal("0.10"):
                spikes.append({"payRunId": run_id, "costCenter": cc, "overtimeHours": f"{ot:.2f}"})

    late = next(e for e in employees if e.position.position_id == LATE_PAY_POSITION and e.termination_date)
    late_timesheets = [t for t in timesheets if t["workerId"] == late.worker_id
                       and date.fromisoformat(t["weekEnding"]) - timedelta(days=6) > late.termination_date]
    return {
        "variance": {"payRunId": variance_run, "costCenter": VARIANCE_CC, "account": "6010",
                     "payrollMinusLedger": f"{VARIANCE_AMOUNT:.2f}"},
        "unmappedCostCenter": {"costCenter": "MOB-DTN", "amount": f"{unmapped:.2f}"},
        "overtimeSpikes": spikes,
        "paidAfterTermination": [{"employeeId": late.employee_id, "workerId": late.worker_id, "timesheetId": t["timesheetId"],
                                  "terminationDate": late.termination_date.isoformat()} for t in late_timesheets],
        "rejectedTimesheets": [t["timesheetId"] for t in timesheets if t["regularHours"] < 0],
        "hrisPayrollMatching": {
            "inHrisNotPayroll": [e.employee_id for e in employees if e.in_hris and not e.in_payroll],
            "inPayrollNotHris": [e.worker_id for e in employees if e.in_payroll and not e.in_hris],
            "rateMismatch": [{"employeeId": e.employee_id, "workerId": e.worker_id, "hrisRate": f"{HRIS_RATE:.2f}",
                              "payrollRate": f"{e.position.rate:.2f}"}
                             for e in employees if e.position.position_id == RAISE_POSITION and not e.termination_date],
        },
        "counts": {"employees": sum(1 for e in employees if e.in_hris),
                   "workers": sum(1 for e in employees if e.in_payroll),
                   "timesheets": len(timesheets), "payLines": len(pay_lines),
                   "budgetedPositions": sum(1 for p in positions if p.budgeted)},
    }


def dumps(value) -> str:
    return json.dumps(value, indent=1, ensure_ascii=False) + "\n"


def to_csv(rows) -> str:
    buffer = io.StringIO()
    csv.writer(buffer, lineterminator="\n").writerows(rows)
    return buffer.getvalue()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--check", action="store_true", help="confirm the files on disk match a fresh generation")
    args = parser.parse_args()
    files = generate()
    if args.check:
        stale = [p for p, text in files.items() if not (ROOT / p).exists() or (ROOT / p).read_text() != text]
        if stale:
            print("Out of date: " + ", ".join(stale), file=sys.stderr)
            return 1
        print(f"All {len(files)} files match.")
        return 0
    for path, text in files.items():
        target = ROOT / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)
    print(f"Wrote {len(files)} files.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
