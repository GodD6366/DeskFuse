<script setup lang="ts">
import SignalField from './components/site/SignalField.vue'
import SiteNav from './components/site/SiteNav.vue'
import HeroCross from './components/site/HeroCross.vue'
import LabSection from './components/site/LabSection.vue'
import PrivacySection from './components/site/PrivacySection.vue'
import CompareSection from './components/site/CompareSection.vue'
import DownloadSection from './components/site/DownloadSection.vue'
import HelpSection from './components/site/HelpSection.vue'
import SiteFooter from './components/site/SiteFooter.vue'
</script>

<template>
  <a class="skip-link" href="#main">跳到主要内容</a>
  <SignalField />
  <SiteNav />
  <main id="main" tabindex="-1">
    <HeroCross />
    <LabSection />
    <PrivacySection />
    <CompareSection />
    <DownloadSection />
    <HelpSection />
  </main>
  <SiteFooter />
</template>
