"""Checks which dates terra-calendar-reminders gives a recurring event."""
import datetime as dt
import pathlib
import types
import unittest

SOURCE = pathlib.Path(__file__).resolve().parent.parent / "dot_local/bin/executable_terra-calendar-reminders.tmpl"
tool = types.ModuleType("reminders")
exec("\n".join(SOURCE.read_text().splitlines()[1:-1]), tool.__dict__)


def event(*lines):
    body = "\r\n".join(("BEGIN:VEVENT", "UID:a", "SUMMARY:Check", *lines,
                        "BEGIN:VALARM", "TRIGGER:PT9H", "END:VALARM", "END:VEVENT"))
    return f"BEGIN:VCALENDAR\r\n{body}\r\nEND:VCALENDAR\r\n"


def dates(ics, horizon=dt.datetime(2028, 1, 1)):
    return [start.date().isoformat() for _, _, start, _, _ in tool.events(ics, horizon)]


class Recurrence(unittest.TestCase):
    def test_single_event(self):
        self.assertEqual(list(tool.events(event("DTSTART;VALUE=DATE:20270105"))),
                         [("a", "Check", dt.datetime(2027, 1, 5), True, ["PT9H"])])

    def test_every_three_months(self):
        ics = event("DTSTART;VALUE=DATE:20270201", "RRULE:FREQ=MONTHLY;INTERVAL=3")
        self.assertEqual(dates(ics), ["2027-02-01", "2027-05-01", "2027-08-01", "2027-11-01"])

    def test_month_without_the_day_is_skipped(self):
        ics = event("DTSTART;VALUE=DATE:20270131", "RRULE:FREQ=MONTHLY;COUNT=3")
        self.assertEqual(dates(ics), ["2027-01-31", "2027-03-31", "2027-05-31"])

    def test_first_monday(self):
        ics = event("DTSTART:20270104T090000", "RRULE:FREQ=MONTHLY;BYDAY=1MO;UNTIL=20270301T090000")
        self.assertEqual(dates(ics), ["2027-01-04", "2027-02-01", "2027-03-01"])

    def test_weekly(self):
        ics = event("DTSTART;VALUE=DATE:20270106", "RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,WE;COUNT=3")
        self.assertEqual(dates(ics), ["2027-01-06", "2027-01-18", "2027-01-20"])

    def test_yearly(self):
        ics = event("DTSTART;VALUE=DATE:20270615", "RRULE:FREQ=YEARLY;UNTIL=20290101")
        self.assertEqual(dates(ics, dt.datetime(2031, 1, 1)), ["2027-06-15", "2028-06-15"])

    def test_excluded_and_moved(self):
        ics = event("DTSTART;VALUE=DATE:20270101", "RRULE:FREQ=DAILY;COUNT=4", "EXDATE;VALUE=DATE:20270102")
        ics += event("RECURRENCE-ID;VALUE=DATE:20270103", "DTSTART;VALUE=DATE:20270110")
        self.assertEqual(dates(ics), ["2027-01-01", "2027-01-04", "2027-01-10"])

    def test_unknown_rule_keeps_first_date(self):
        ics = event("DTSTART;VALUE=DATE:20270101", "RRULE:FREQ=MONTHLY;BYSETPOS=1;BYDAY=MO")
        self.assertEqual(dates(ics), ["2027-01-01"])


if __name__ == "__main__":
    unittest.main()
