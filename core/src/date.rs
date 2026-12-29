use crate::i18n::{Language, t, tf};
use serde::{Deserialize, Serialize};
use std::{fmt, str::FromStr};

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(try_from = "String", into = "String")]
pub struct LocalDate {
    year: i32,
    month: u32,
    day: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Month {
    year: i32,
    month: u32,
}

fn days_in_month(year: i32, month: u32) -> u32 {
    match month {
        2 if year % 400 == 0 || (year % 4 == 0 && year % 100 != 0) => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

fn fixed_int(raw: &str, length: usize) -> Option<u32> {
    (raw.len() == length && raw.bytes().all(|b| b.is_ascii_digit())).then(|| raw.parse().ok())?
}

impl LocalDate {
    pub fn new(year: i32, month: u32, day: u32) -> Option<Self> {
        let valid = (0..=9999).contains(&year)
            && (1..=12).contains(&month)
            && (1..=days_in_month(year, month)).contains(&day);
        valid.then_some(Self { year, month, day })
    }

    // Days since 1970-01-01, by Howard Hinnant's `days_from_civil`.
    fn epoch_day(self) -> i64 {
        let y = i64::from(self.year) - i64::from(self.month <= 2);
        let era = y.div_euclid(400);
        let shifted = i64::from((self.month + 9) % 12);
        let day_of_year = (153 * shifted + 2) / 5 + i64::from(self.day) - 1;
        let year_of_era = y.rem_euclid(400);
        era * 146_097 + year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year
            - 719_468
    }

    fn from_epoch_day(day: i64) -> Self {
        let z = day + 719_468;
        let day_of_era = z.rem_euclid(146_097);
        let year_of_era =
            (day_of_era - day_of_era / 1_460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
        let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
        let shifted = (5 * day_of_year + 2) / 153;
        let month = if shifted < 10 {
            shifted + 3
        } else {
            shifted - 9
        } as u32;
        let year = year_of_era + z.div_euclid(146_097) * 400 + i64::from(month <= 2);
        Self {
            year: year as i32,
            month,
            day: (day_of_year - (153 * shifted + 2) / 5 + 1) as u32,
        }
    }

    pub fn add_days(self, days: i64) -> Self {
        Self::from_epoch_day(self.epoch_day() + days)
    }

    /// Monday is 0.
    pub fn weekday(self) -> usize {
        (self.epoch_day() + 3).rem_euclid(7) as usize
    }

    pub fn month(self) -> Month {
        Month {
            year: self.year,
            month: self.month,
        }
    }

    pub fn day(self) -> u32 {
        self.day
    }

    pub fn display(self, lang: Language) -> String {
        format!("{}, {}", self.short(lang), self.year)
    }

    pub fn short(self, lang: Language) -> String {
        const KEYS: [&str; 12] = [
            "DateMonthJan",
            "DateMonthFeb",
            "DateMonthMar",
            "DateMonthApr",
            "DateMonthMay",
            "DateMonthJun",
            "DateMonthJul",
            "DateMonthAug",
            "DateMonthSep",
            "DateMonthOct",
            "DateMonthNov",
            "DateMonthDec",
        ];
        format!("{} {}", t(lang, KEYS[self.month as usize - 1]), self.day)
    }

    pub fn long(self, lang: Language) -> String {
        const KEYS: [&str; 7] = [
            "DateWeekdayMonday",
            "DateWeekdayTuesday",
            "DateWeekdayWednesday",
            "DateWeekdayThursday",
            "DateWeekdayFriday",
            "DateWeekdaySaturday",
            "DateWeekdaySunday",
        ];
        format!(
            "{}, {} {}",
            t(lang, KEYS[self.weekday()]),
            self.month().name(lang),
            self.day
        )
    }
}

impl fmt::Display for LocalDate {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:04}-{:02}-{:02}", self.year, self.month, self.day)
    }
}

impl FromStr for LocalDate {
    type Err = String;
    fn from_str(raw: &str) -> Result<Self, String> {
        let mut parts = raw.split('-');
        (|| {
            let (y, m, d) = (parts.next()?, parts.next()?, parts.next()?);
            if parts.next().is_some() {
                return None;
            }
            Self::new(fixed_int(y, 4)? as i32, fixed_int(m, 2)?, fixed_int(d, 2)?)
        })()
        .ok_or_else(|| format!("invalid local date: {raw}"))
    }
}

impl TryFrom<String> for LocalDate {
    type Error = String;
    fn try_from(raw: String) -> Result<Self, String> {
        raw.parse()
    }
}

impl From<LocalDate> for String {
    fn from(date: LocalDate) -> Self {
        date.to_string()
    }
}

impl Month {
    pub fn shift(self, months: i32) -> Self {
        let zero_based = self.year * 12 + self.month as i32 - 1 + months;
        Self {
            year: zero_based.div_euclid(12),
            month: zero_based.rem_euclid(12) as u32 + 1,
        }
    }

    pub fn first(self) -> LocalDate {
        LocalDate {
            year: self.year,
            month: self.month,
            day: 1,
        }
    }

    pub fn last(self) -> LocalDate {
        LocalDate {
            year: self.year,
            month: self.month,
            day: days_in_month(self.year, self.month),
        }
    }

    /// Weeks start on Monday; `None` pads the first and last week.
    pub fn cells(self) -> Vec<Option<LocalDate>> {
        let mut cells = vec![None; self.first().weekday()];
        cells.extend((1..=self.last().day).map(|day| {
            Some(LocalDate {
                day,
                ..self.first()
            })
        }));
        cells.resize(cells.len().next_multiple_of(7), None);
        cells
    }

    pub fn name(self, lang: Language) -> String {
        const KEYS: [&str; 12] = [
            "CalendarMonthJanuary",
            "CalendarMonthFebruary",
            "CalendarMonthMarch",
            "CalendarMonthApril",
            "CalendarMonthMay",
            "CalendarMonthJune",
            "CalendarMonthJuly",
            "CalendarMonthAugust",
            "CalendarMonthSeptember",
            "CalendarMonthOctober",
            "CalendarMonthNovember",
            "CalendarMonthDecember",
        ];
        t(lang, KEYS[self.month as usize - 1])
    }

    pub fn label(self, lang: Language) -> String {
        tf(
            lang,
            "CalendarMonthYear",
            &[&self.name(lang), &self.year.to_string()],
        )
    }
}

impl fmt::Display for Month {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:04}-{:02}", self.year, self.month)
    }
}

impl FromStr for Month {
    type Err = String;
    fn from_str(raw: &str) -> Result<Self, String> {
        format!("{raw}-01")
            .parse::<LocalDate>()
            .map(LocalDate::month)
    }
}

/// Server timestamps start with their date.
pub fn display_timestamp(lang: Language, raw: &str) -> String {
    raw.get(..10)
        .and_then(|d| d.parse::<LocalDate>().ok())
        .map_or_else(|| raw.to_owned(), |d| d.display(lang))
}
