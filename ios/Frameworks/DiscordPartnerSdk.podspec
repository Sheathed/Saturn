Pod::Spec.new do |s|
  s.name             = 'DiscordPartnerSdk'
  s.version          = '1.11.24259'
  s.summary          = 'Optional local Discord Social SDK xcframework for Saturn iOS Rich Presence.'
  s.homepage         = 'https://saturn.kim'
  s.license          = { :type => 'Proprietary' }
  s.author           = { 'Saturn' => 'dev@saturn.kim' }
  s.source           = { :path => '.' }
  s.platform         = :ios, '15.0'
  s.vendored_frameworks = 'discord_partner_sdk.xcframework'
end
