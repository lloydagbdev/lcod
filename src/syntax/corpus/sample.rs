//! A small task board: ordinary Rust that uses a good part of the language.
//! It was written for the syntax corpus and is not meant to be built.

use std::collections::HashMap;
use std::fmt::{self, Display};
use std::sync::mpsc::{self, Receiver, Sender};

const MAX_TASKS: usize = 1_024;
const VERSION: &str = "2.1.0";
const MASK: u32 = 0b1010_1010;
const FLAGS: u64 = 0xdead_beef;
const OTHERS: u32 = 0o755;
const SEPARATOR: char = '|';

/// How urgent a task is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Priority {
    Low = 0,
    Normal = 1,
    High = 2,
}

impl Priority {
    pub fn label(self) -> &'static str {
        match self {
            Priority::Low => "low",
            Priority::Normal => "normal",
            Priority::High => "high",
        }
    }
}

/* A block comment, with a /* nested comment */ inside it, as Rust allows. */

/// A unit of work with an optional owner.
#[derive(Debug, Clone)]
pub struct Task {
    pub id: u64,
    pub title: String,
    pub priority: Priority,
    pub done: bool,
    owner: Option<String>,
}

impl Task {
    pub fn new(id: u64, title: impl Into<String>) -> Self {
        Self {
            id,
            title: title.into(),
            priority: Priority::Normal,
            done: false,
            owner: None,
        }
    }

    pub fn is_open(&self) -> bool {
        !self.done
    }

    fn describe(&self) -> String {
        format!("#{} {}{}{}", self.id, self.title, SEPARATOR, self.priority.label())
    }
}

impl Display for Task {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.describe())
    }
}

/// Things a board can fail with.
#[derive(Debug)]
pub enum BoardError {
    Full,
    Missing(u64),
}

pub struct Board {
    tasks: HashMap<u64, Task>,
    order: Vec<u64>,
    next_id: u64,
}

impl Board {
    pub fn new() -> Self {
        Board {
            tasks: HashMap::new(),
            order: Vec::new(),
            next_id: 1,
        }
    }

    pub fn push(&mut self, title: &str, priority: Priority) -> Result<u64, BoardError> {
        if self.tasks.len() >= MAX_TASKS {
            return Err(BoardError::Full);
        }
        let id = self.next_id;
        self.next_id += 1;
        let mut task = Task::new(id, title);
        task.priority = priority;
        self.tasks.insert(id, task);
        self.order.push(id);
        Ok(id)
    }

    pub fn open_count(&self) -> usize {
        self.tasks.values().filter(|task| task.is_open()).count()
    }
}

fn main() -> Result<(), BoardError> {
    let mut board = Board::new();
    let raw = r#"a "raw" \ string"#;
    let urgent = board.push("fix the \"urgent\" bug\n", Priority::High)?;
    board.push("write docs\twith tabs", Priority::Low)?;
    board.push(&format!("ship it: {raw}"), Priority::Normal)?;

    let (tx, rx): (Sender<u64>, Receiver<u64>) = mpsc::channel();
    tx.send(urgent).ok();

    let mut finished = 0u32;
    for id in rx.try_iter().take(3) {
        if let Some(task) = board.tasks.get_mut(&id) {
            task.done = true;
            finished += 1;
        }
    }

    let ids: Vec<u64> = board.order.iter().copied().filter(|id| *id != 0).collect();
    let total: u64 = ids.iter().sum();
    let scale = 1.5e-3_f64 * total as f64;

    println!(
        "v{} {} tasks, {} open, {:.2} scale, mask {:x} flags {} others {}",
        VERSION,
        finished,
        board.open_count(),
        scale,
        MASK,
        FLAGS,
        OTHERS,
    );

    let mut n = 0;
    while n < 2 {
        n += 1;
    }
    println!("done after {} rounds", n);
    Ok(())
}
