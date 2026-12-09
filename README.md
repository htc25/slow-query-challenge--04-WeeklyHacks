<!-- ![ShopRush — The Slow Query Challenge](participants/assets/shoprush-banner.png) -->

# ShopRush - The Slow Query Challenge

### `#04` - Weekly Hacks

> Millions of records. One slow query. Can you find the bottleneck?

## The Story

ShopRush has millions of records, and its reporting query isn't performing well.

Your challenge is to investigate the bottleneck, optimize the query, and make it faster without compromising the results.

**Your goal: Make it fast. Keep it correct.**

---

## Getting Started

### 1. Fork & Clone

Fork this repository to your GitHub account, then clone your fork:

```bash
git clone https://github.com/YOUR-USERNAME/slow-query-challenge--04-WeeklyHacks.git
cd slow-query-challenge--04-WeeklyHacks/participants
```

### 2. Start the Database

Make sure Docker Desktop is running, then execute from the `participants/` directory:

```bash
docker compose up -d
```

The initial database setup may take a few minutes.

### 3. Connect to PostgreSQL

Connect using DBeaver or any PostgreSQL client.

| Setting | Value |
|:---|:---|
| **Host** | `localhost` |
| **Port** | `5433` |
| **Database** | `shoprush` |
| **Username** | `htc` |
| **Password** | `htc123` |

### 4. Meet Your Slow Query

From the `participants/` directory, open `challenge/slow_report.sql`.

Run it and note how long it takes. Investigate its execution plan and start optimizing!

---

## Submissions

Ready with your optimization? Here's how to submit:

1. Create a folder inside `participants/submissions/` named after your **Discord username**.
2. Add your optimized query as `query.sql`.
3. Add a `writeup.md` explaining your approach.
4. If your solution needs anything beyond the query itself, add a `setup.sql` containing those statements. It will be run before `query.sql` on a fresh copy of the database.
5. Include any other files needed to reproduce your solution.
6. Commit and push your changes to your fork.
7. Open a **Pull Request (PR)** against the `submissions` branch of the official repository.

### Expected Submission Structure

```text
participants/submissions/
└── your-discord-username/
    ├── setup.sql       # Optional
    ├── query.sql
    ├── writeup.md
    └── other-files/   # If needed
```

### What to Include in `writeup.md`

- What was making the original query slow?
- What approach did you take?
- What improvements did you achieve?
- Before-and-after execution time and execution plans.

**Please submit one Pull Request per participant.**

---

## Questions & Support

Need help or facing a technical issue?

Join the **Hack The Core Discord server** and open a ticket through the Discord ticket system.

---

<p align="center">

**Happy Hacking!** 🚀
 _-Team Hack The Core_

</p>
