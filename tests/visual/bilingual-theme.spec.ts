import { expect, test } from '@playwright/test'
import { visualAppOrigin } from './helpers/sign-in'

const publicPages = [
  { name: 'home', path: '/' },
  { name: 'login', path: '/login' },
  { name: 'register', path: '/register' },
  { name: 'reset-password', path: '/reset-password' },
] as const
const locales = ['en', 'ar'] as const
const themes = ['light', 'dark'] as const

test.describe('Global bilingual and theme controls', () => {
  for (const pageInfo of publicPages) {
    for (const locale of locales) {
      for (const theme of themes) {
        test(`${pageInfo.name} renders in ${locale} and ${theme}`, async ({ page, context }) => {
          await context.addCookies([
            { name: 'testo_language', value: locale, url: visualAppOrigin() },
            { name: 'testo_theme', value: theme, url: visualAppOrigin() },
          ])
          await page.addInitScript(({ selectedLocale, selectedTheme }) => {
            localStorage.setItem('testo_language', selectedLocale)
            localStorage.setItem('testo_theme', selectedTheme)
          }, { selectedLocale: locale, selectedTheme: theme })

          await page.goto(pageInfo.path, { waitUntil: 'domcontentloaded' })
          if (pageInfo.name === 'home') {
            await expect(page.getByRole('heading', { name: locale === 'en' ? 'Discover courses that open new possibilities' : 'اكتشف كورسات تفتح لك آفاقًا جديدة' })).toBeVisible()
          }
          await expect(page.locator('html')).toHaveAttribute('lang', locale)
          await expect(page.locator('html')).toHaveAttribute('dir', locale === 'ar' ? 'rtl' : 'ltr')
          if (theme === 'dark') await expect(page.locator('html')).toHaveClass(/\bdark\b/)
          else await expect(page.locator('html')).not.toHaveClass(/\bdark\b/)

          // Language/theme are toggle buttons now (PreferenceControls), not selects.
          const languageButton = page.locator('[data-preference-controls] button').first()
          const themeButton = page.locator('[data-preference-controls] button').nth(1)
          await expect(languageButton).toBeVisible()
          await expect(themeButton).toHaveAttribute('aria-pressed', theme === 'dark' ? 'true' : 'false')

          const nextLocale = locale === 'en' ? 'ar' : 'en'
          // Click can land before hydration; retry until the toggle takes effect.
          await expect(async () => {
            if ((await page.locator('html').getAttribute('lang')) !== nextLocale) await languageButton.click()
            await expect(page.locator('html')).toHaveAttribute('lang', nextLocale, { timeout: 2_000 })
          }).toPass({ timeout: 15_000 })
          await expect(page.locator('html')).toHaveAttribute('dir', nextLocale === 'ar' ? 'rtl' : 'ltr')
          await themeButton.click()
          if (theme === 'light') await expect(page.locator('html')).toHaveClass(/\bdark\b/)
          else await expect(page.locator('html')).not.toHaveClass(/\bdark\b/)

          // Each public screen is snapshotted in all four supported combinations.
          await expect(async () => {
            if ((await page.locator('html').getAttribute('lang')) !== locale) await languageButton.click()
            await expect(page.locator('html')).toHaveAttribute('lang', locale, { timeout: 2_000 })
          }).toPass({ timeout: 15_000 })
          await themeButton.click()
          if (theme === 'dark') await expect(page.locator('html')).toHaveClass(/\bdark\b/)
          else await expect(page.locator('html')).not.toHaveClass(/\bdark\b/)
          await page.evaluate(() => document.fonts.ready)
          await page.waitForLoadState('networkidle').catch(() => undefined)
          await expect(page).toHaveScreenshot(`${pageInfo.name}-${locale}-${theme}.png`, {
            // Home is a long marketing page: full-page height varies with
            // runner font metrics (CI ar height differed by 25px), so the
            // home baseline is the viewport. Other pages stay full-page.
            fullPage: pageInfo.name !== 'home',
            animations: 'disabled',
            // Mask the footer copyright line: its year is date-dependent.
            mask: [page.locator('footer .manjam-footer-bottom, footer .auth-copyright')],
            maxDiffPixelRatio: 0.02,
          })
        })
      }
    }
  }
})
