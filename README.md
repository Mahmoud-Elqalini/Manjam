<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="public/images/logo/manjam-logo-horizontal-dark.svg">
    <img src="public/images/logo/manjam-logo-horizontal-light.svg" alt="Manjam" width="300">
  </picture>
</p>

<h1 align="center">Manjam | منجم</h1>

<p align="center">
  <strong>A secure, bilingual learning and examination platform built with Next.js, TypeScript, and Supabase.</strong>
</p>

<p align="center">
  Arabic/English · RTL/LTR · Light/Dark · Relationship-based authorization · Server-enforced exam integrity
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Next.js-16-black?logo=next.js" alt="Next.js 16" />
  <img src="https://img.shields.io/badge/React-19-61dafb?logo=react&logoColor=black" alt="React 19" />
  <img src="https://img.shields.io/badge/TypeScript-5-3178c6?logo=typescript&logoColor=white" alt="TypeScript" />
  <img src="https://img.shields.io/badge/Supabase-PostgreSQL-3ecf8e?logo=supabase&logoColor=white" alt="Supabase and PostgreSQL" />
  <a href="https://github.com/Mahmoud-Elqalini/Testo.ai/actions/workflows/playwright.yml"><img src="https://github.com/Mahmoud-Elqalini/Testo.ai/actions/workflows/playwright.yml/badge.svg" alt="Playwright Tests" /></a>
</p>

<p align="center">
  <a href="https://manjamai.vercel.app/"><strong>Live demo</strong></a>
</p>

> **Project status:** Manjam is under active development. It is the current product name; this repository retains its original **Testo.ai** name while the remaining legacy identifiers are migrated.

## Overview

Manjam helps instructors create groups and timed exams, invite participants, and control exactly who can access each assessment. Learners use the same unified account to join groups, take exams, autosave answers, and review their results when grading is complete.

The platform was designed around a simple principle: **exam integrity and authorization should be enforced by the server and database, not trusted to the browser.**

### Full-stack scope

| Layer | Implemented scope |
| --- | --- |
| Product UI | 15 Next.js routes covering public discovery, authentication, unified dashboard, teaching, groups, exam creation/publishing, exam taking, and results |
| Application services | Typed TypeScript services for identity, groups, invitations, exams, attempts, dashboard data, preferences, and results |
| Backend | Supabase Auth, PostgreSQL, SQL RPCs, triggers, `pg_cron`, and 4 Edge Functions for the secure attempt lifecycle |
| Database evolution | 24 versioned migrations covering schema, Row Level Security, relationship-based authorization, invitations, timing, grading visibility, and integrity constraints |
| Quality | 62 unit, integration, security, visual, and end-to-end test/spec files, plus GitHub Actions CI |
| Experience | Arabic RTL and English LTR, light/dark themes, responsive layouts, debounced autosave, and offline-aware exam behavior |

## What Manjam does

| Teaching | Learning |
| --- | --- |
| Create and manage groups | Join groups through invitation codes |
| Build MCQ and essay exams with weighted questions | See upcoming and previous exams in one dashboard |
| Schedule and publish exams for selected groups | Take timed exams with automatic answer saving |
| Rotate, revoke, or expire group invitations | Resume an in-progress attempt safely |
| Review participant attempts and results | View scores and question breakdowns after grading |

## Highlights

- **Unified identity:** one account can both learn and teach; access depends on ownership, membership, or participation rather than a fixed student/admin role.
- **Secure group invitations:** invitation codes are hashed at rest, expire automatically, can be rotated or revoked, and are protected by rate limiting (temporary block after repeated failed attempts) and generic failure responses.
- **Server-authoritative timing:** every attempt shares the exam's fixed deadline. Late joiners receive only the remaining time, and expired attempts are closed automatically with `pg_cron`.
- **Debounced autosave:** MCQ and essay answers save automatically with visible sync state, without sending a request on every keystroke.
- **Protected grading data:** correct choices and essay reference answers are never included in the participant's exam payload. They are revealed only after a closed attempt is fully graded.
- **Bilingual, accessible experience:** full Arabic RTL and English LTR layouts, light and dark themes, responsive dashboards, keyboard focus states, and localized empty/error states.
- **Public course discovery:** a public Manjam home page includes course search, currently backed by development fixtures (`NEXT_PUBLIC_USE_MOCK_COURSES`) while the courses feature is in progress.

## Security by design

Manjam treats authorization as a database concern, not a UI convenience:

- PostgreSQL **Row Level Security (RLS)** protects groups, exams, attempts, answers, profiles, and results.
- Sensitive attempt operations run through Supabase **Edge Functions** and database RPCs using the caller's authenticated identity.
- Client-supplied user IDs and relationship claims are never trusted for authorization.
- Exam owners cannot take their own exams, and group owners cannot join their own groups.
- Profile visibility is minimized: owners can see only the participant information required for a legitimate group or exam relationship.
- Exam content becomes immutable once the first attempt starts, so every participant receives the same questions and conditions.
- Security behavior is covered by dedicated allow/deny tests for RLS policies, RPCs, triggers, and Edge Function paths.

## Tech stack

| Area | Technologies |
| --- | --- |
| Frontend | Next.js 16, React 19, TypeScript, Tailwind CSS 4, TanStack Query, Lucide |
| Backend | Supabase Auth, PostgreSQL, Row Level Security, SQL RPCs, Edge Functions, `pg_cron` |
| Testing | Vitest, Testing Library, Playwright, Supabase security/integration tests |
| Quality | ESLint, TypeScript, GitHub Actions CI |
| Product process | Spec-driven development, documented design system, versioned database migrations |

## Architecture

```text
src/
  app/          Next.js routes for public, dashboard, teaching, and exam flows
  components/   Shared UI, dashboard, group, exam, and results components
  lib/
    services/   Typed application services for exams, groups, attempts, and results
    supabase/   Browser/server Supabase clients
    i18n/       Arabic and English localization
  locales/      Arabic and English message catalogs

supabase/
  migrations/   Versioned schema, RLS, RPC, trigger, and cron migrations
  functions/    Edge Functions for the secure attempt lifecycle
  tests/        Database and authorization security checks

specs/          Product specifications, plans, research, and task breakdowns
tests/          Unit, security, visual, and end-to-end tests
```

The database currently evolves through **24 versioned migrations**, with four Edge Functions handling the attempt lifecycle: `start-attempt`, `get-exam-questions`, `save-answer`, and `submit-attempt`.

## Getting started

### Prerequisites

- Node.js version specified in [`.nvmrc`](.nvmrc)
- npm
- Docker, for the local Supabase stack

### Run locally

```bash
git clone https://github.com/Mahmoud-Elqalini/Testo.ai.git
cd Testo.ai
npm ci
npx supabase start
cp .env.example .env.local
```

Fill `.env.local` with the local values reported by:

```bash
npx supabase status
```

Then serve the Edge Functions in one terminal:

```bash
npx supabase functions serve
```

And start the web application in another:

```bash
npm run dev
```

Open [http://localhost:3000](http://localhost:3000).

> `SUPABASE_SERVICE_ROLE_KEY` is used only by integration tests. Never expose it to the browser or commit a real key.

## Quality checks

```bash
npm run lint
npm test
npm run build
npx playwright install
npm run test:e2e
```

GitHub Actions runs the unit/integration suite and Playwright end-to-end tests on pushes and pull requests targeting `main`.

## Deployment

- **Live demo:** [manjamai.vercel.app](https://manjamai.vercel.app/)
- The application is also deployed on Cloudflare; the Vercel deployment is the primary public demo linked from this repository.

## Roadmap

Manjam is being expanded in documented, spec-driven stages. Current planned areas include:

- Courses
- Automated grading workflows
- Notifications
- Instructor insights and reporting
- Continued migration of legacy Testo identifiers to the Manjam brand

## Author

Built by **[Mahmoud Elqalini](https://github.com/Mahmoud-Elqalini)**.

- LinkedIn: [mahmoudelqalini](https://www.linkedin.com/in/mahmoudelqalini/)
- GitHub: [Mahmoud-Elqalini](https://github.com/Mahmoud-Elqalini)
