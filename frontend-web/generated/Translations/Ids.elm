module Translations.Ids exposing (TranslationId(..))


type TranslationId
    = TidApiErrorAdminAlreadyExists
    | TidApiErrorApiKeyLimitReached
    | TidApiErrorApiKeyNotFound
    | TidApiErrorBadBody
    | TidApiErrorBadUrl
    | TidApiErrorCannotDisableAdmin
    | TidApiErrorIdentityDisabled
    | TidApiErrorInsufficientScope
    | TidApiErrorInvalidApiKeyExpiry
    | TidApiErrorInvalidApiKeyName
    | TidApiErrorInvalidApiKeyScope
    | TidApiErrorInvalidCredentials
    | TidApiErrorInvalidPassword
    | TidApiErrorNetwork
    | TidApiErrorRateLimited
    | TidApiErrorRateLimitedSeconds String
    | TidApiErrorServer
    | TidApiErrorTimeout
    | TidApiErrorUsernameTaken
    | TidApiKeysConfirmRevoke
    | TidApiKeysCopied
    | TidApiKeysCopy
    | TidApiKeysCopyAria
    | TidApiKeysCopyFailed
    | TidApiKeysCopying
    | TidApiKeysCreate
    | TidApiKeysCreateDescription
    | TidApiKeysCreateTitle
    | TidApiKeysCreatedOn String
    | TidApiKeysCreatedTitle
    | TidApiKeysCreatedWarning
    | TidApiKeysDescription
    | TidApiKeysDetails
    | TidApiKeysDone
    | TidApiKeysEmpty
    | TidApiKeysExpires String
    | TidApiKeysExpiry
    | TidApiKeysExpiry30Days
    | TidApiKeysExpiry365Days
    | TidApiKeysExpiry90Days
    | TidApiKeysExpiryNever
    | TidApiKeysHint String
    | TidApiKeysLastUsed String
    | TidApiKeysName
    | TidApiKeysNameInvalid
    | TidApiKeysNameRequired
    | TidApiKeysNameTooLong
    | TidApiKeysNeverExpires
    | TidApiKeysNeverUsed
    | TidApiKeysRevoke
    | TidApiKeysRevokeDescription String String
    | TidApiKeysRevokeNamed String
    | TidApiKeysRevokeTitle
    | TidApiKeysRevoking
    | TidApiKeysScope
    | TidApiKeysScopeRead
    | TidApiKeysScopeReadDescription
    | TidApiKeysScopeReadWrite
    | TidApiKeysScopeReadWriteDescription
    | TidApiKeysScopeUnknown
    | TidApiKeysSecretLabel
    | TidApiKeysUsage
    | TidApiKeysUsageExample
    | TidAssistantBusy
    | TidAssistantChoosePhotos
    | TidAssistantConversationMessageTooLong
    | TidAssistantNetworkError
    | TidAssistantRateLimitedRetry String
    | TidAssistantRemovePhoto
    | TidAssistantSend
    | TidAssistantTimeout
    | TidCalendarMonthApril
    | TidCalendarMonthAugust
    | TidCalendarMonthDecember
    | TidCalendarMonthFebruary
    | TidCalendarMonthJanuary
    | TidCalendarMonthJuly
    | TidCalendarMonthJune
    | TidCalendarMonthMarch
    | TidCalendarMonthMay
    | TidCalendarMonthNovember
    | TidCalendarMonthOctober
    | TidCalendarMonthSeptember
    | TidCalendarMonthYear String String
    | TidChatAdd
    | TidChatAllNutrients
    | TidChatBarcode
    | TidChatChangedSinceFound String
    | TidChatCopiedFood
    | TidChatCopiedIntoLibrary
    | TidChatDone
    | TidChatEditEntry
    | TidChatEditFood
    | TidChatEditHint
    | TidChatEditedFood
    | TidChatErrorInvalidAmount String
    | TidChatErrorInvalidBarcode
    | TidChatErrorInvalidFood
    | TidChatErrorServingName
    | TidChatErrorTooMuchText
    | TidChatEstimate
    | TidChatFoodChanged
    | TidChatFoundOnline String
    | TidChatFromLibrary
    | TidChatFromPhoto
    | TidChatFromYourMessage
    | TidChatHideNutrients
    | TidChatIncomplete
    | TidChatIntroBody
    | TidChatIntroTitle
    | TidChatMacroCarbs
    | TidChatMacroFat
    | TidChatMacroProtein
    | TidChatMaybeSaved String
    | TidChatNew
    | TidChatNewConfirmBody
    | TidChatNewConfirmTitle
    | TidChatNewFood
    | TidChatNoChanges
    | TidChatNotSaved String
    | TidChatOpenPage
    | TidChatPastEntriesKept
    | TidChatPer100g
    | TidChatPhoto
    | TidChatPhotoLimit
    | TidChatPhotoUnreadable
    | TidChatPortionUnit
    | TidChatPreparingPhotos
    | TidChatPromptFirst
    | TidChatPromptNext
    | TidChatRemoveBarcode
    | TidChatRemoveFromCard
    | TidChatRemoveServing String
    | TidChatSaveAll
    | TidChatSaveFoodFirst
    | TidChatSaveRest
    | TidChatSaved
    | TidChatSavedCount String String
    | TidChatSavedNote String
    | TidChatScanBarcode
    | TidChatSearchedWeb String
    | TidChatServingGrams
    | TidChatServingName
    | TidChatTotal
    | TidChatTypeBarcode
    | TidChatUnavailableBody
    | TidChatUnavailableTitle
    | TidChatUseBarcode
    | TidChatWarningAmbiguousColumn
    | TidChatWarningBasisAssumed
    | TidChatWarningConvertedFromServing
    | TidChatWarningEnergyMismatch
    | TidChatWarningFoundByBarcode
    | TidChatWarningNameDiffers
    | TidChatWarningSourcesDisagree
    | TidChatWorking
    | TidCommonCancel
    | TidCommonClose
    | TidCommonCreated
    | TidCommonCreating
    | TidCommonDisplayName
    | TidCommonLoading
    | TidCommonNewVersionAvailable
    | TidCommonNoneSuggested
    | TidCommonNotSpecified
    | TidCommonPassword
    | TidCommonProfile
    | TidCommonRouteNotMigrated
    | TidCommonSave
    | TidCommonSaving
    | TidCommonSignedIn
    | TidCommonSignedInAs String
    | TidCommonStatus
    | TidCommonTapToRefresh
    | TidCommonThemeDark
    | TidCommonThemeLight
    | TidCommonThemeSystem
    | TidCommonUsername
    | TidCommonUsernameRequired
    | TidCustomFoodConfirmDelete
    | TidCustomFoodDelete
    | TidCustomFoodDeleteConfirmDescription
    | TidCustomFoodDeleteConfirmTitle
    | TidCustomFoodDeleting
    | TidCustomFoodDuplicateServingUnit String
    | TidCustomFoodInvalidDefaultPortion
    | TidCustomFoodInvalidNutrientAmount String
    | TidCustomFoodInvalidServingGrams String
    | TidCustomFoodListEmpty
    | TidCustomFoodNameRequired
    | TidCustomFoodSave
    | TidDateMonthApr
    | TidDateMonthAug
    | TidDateMonthDec
    | TidDateMonthFeb
    | TidDateMonthJan
    | TidDateMonthJul
    | TidDateMonthJun
    | TidDateMonthMar
    | TidDateMonthMay
    | TidDateMonthNov
    | TidDateMonthOct
    | TidDateMonthSep
    | TidDateWeekdayFriday
    | TidDateWeekdayMonday
    | TidDateWeekdaySaturday
    | TidDateWeekdaySunday
    | TidDateWeekdayThursday
    | TidDateWeekdayTuesday
    | TidDateWeekdayWednesday
    | TidDiaryAddFood
    | TidDiaryCalendarDayAriaLogged String String
    | TidDiaryCalendarDayAriaNoFood String
    | TidDiaryCalendarLoadEarlier
    | TidDiaryCalendarWeekdayFri
    | TidDiaryCalendarWeekdayMon
    | TidDiaryCalendarWeekdaySat
    | TidDiaryCalendarWeekdaySun
    | TidDiaryCalendarWeekdayThu
    | TidDiaryCalendarWeekdayTue
    | TidDiaryCalendarWeekdayWed
    | TidDiaryCalories
    | TidDiaryCarbs
    | TidDiaryDetails
    | TidDiaryEditGoals
    | TidDiaryGoalMet
    | TidDiaryKcal String
    | TidDiaryKcalEaten
    | TidDiaryKcalLeft String
    | TidDiaryKcalLeftUnit
    | TidDiaryKcalOver String
    | TidDiaryKcalOverUnit
    | TidDiaryLogLatestFrom String
    | TidDiaryLogging
    | TidDiaryMacroGrams String
    | TidDiaryMacroGramsWithTarget String String
    | TidDiaryMacroLineGrams String String String
    | TidDiaryMacroLinePercent String String String
    | TidDiaryMacroModeGrams
    | TidDiaryMacroModePercent
    | TidDiaryMacroSummaryGrams String String String
    | TidDiaryMacroSummaryPercent String String String
    | TidDiaryMacros
    | TidDiaryManageMealSlots
    | TidDiaryNextDay
    | TidDiaryNoItems
    | TidDiaryOfKcal String
    | TidDiaryOnTarget
    | TidDiaryOpenCalendar
    | TidDiaryOpenCalendarFor String
    | TidDiaryOther
    | TidDiaryPreviousDay
    | TidDiaryProteinGoalReached
    | TidDiarySettingsMealSlotsDescription
    | TidDiarySettingsMealSlotsTitle
    | TidDiarySettingsSave
    | TidDiarySettingsSaved
    | TidDiarySettingsSelectAtLeastOne
    | TidDiaryToday
    | TidFoodEditorAddCategory
    | TidFoodEditorAddNutrient
    | TidFoodEditorAddRowHint
    | TidFoodEditorAddServing
    | TidFoodEditorAmountForPortion
    | TidFoodEditorAmountPer100g
    | TidFoodEditorBasicInfo
    | TidFoodEditorBrand
    | TidFoodEditorCategories
    | TidFoodEditorCategoriesHint
    | TidFoodEditorDateLabel
    | TidFoodEditorDefaultPortion
    | TidFoodEditorDefaultPortionHint100g
    | TidFoodEditorDefaultPortionHintCount
    | TidFoodEditorDefaultPortionHintGrams
    | TidFoodEditorDefaultPortionHintServing
    | TidFoodEditorDefaultQuantity
    | TidFoodEditorDefaultUnit
    | TidFoodEditorErrorDuplicateNutrient
    | TidFoodEditorErrorDuplicateServingUnit String
    | TidFoodEditorErrorFoodNameRequired
    | TidFoodEditorErrorGreaterThanZero String
    | TidFoodEditorErrorInvalidDate
    | TidFoodEditorErrorInvalidDefaultPortion
    | TidFoodEditorErrorNameRequired
    | TidFoodEditorErrorNotConfigured
    | TidFoodEditorErrorNumberGreaterThanZero String
    | TidFoodEditorErrorNutrientAmountNonNegative String
    | TidFoodEditorErrorNutrientRequired String
    | TidFoodEditorErrorPortionTooLarge
    | TidFoodEditorErrorPortionWeightRequired
    | TidFoodEditorErrorRequiredNumber String
    | TidFoodEditorErrorSelectNutrient
    | TidFoodEditorErrorServingGramsPositive String
    | TidFoodEditorErrorZeroOrGreater String
    | TidFoodEditorGrams
    | TidFoodEditorGramsPerUnit
    | TidFoodEditorKeepsBarcode String
    | TidFoodEditorLabelPortionWeight
    | TidFoodEditorLogDetails
    | TidFoodEditorLoggedPortion
    | TidFoodEditorLoggedPortionHint
    | TidFoodEditorMealNone
    | TidFoodEditorName
    | TidFoodEditorNoCategories
    | TidFoodEditorNoDefault
    | TidFoodEditorNotes
    | TidFoodEditorNutrientsTitle
    | TidFoodEditorPortionHint
    | TidFoodEditorPortionNutrition
    | TidFoodEditorPortionUnit
    | TidFoodEditorPortionWeightLabel
    | TidFoodEditorRemove
    | TidFoodEditorSaveToFoods
    | TidFoodEditorSaveToFoodsDescription
    | TidFoodEditorSelectNutrient
    | TidFoodEditorServings
    | TidFoodEditorServingsEmpty
    | TidFoodEditorUnitPlaceholder
    | TidFoodEditorUses String
    | TidFoodLogAmountRequired
    | TidFoodLogDelete
    | TidFoodLogDeleteConfirmDescription
    | TidFoodLogDeleteConfirmTitle
    | TidFoodLogInvalidDeviceDate
    | TidFoodLogLogged String
    | TidFoodLogNotes
    | TidFoodLogRetryLogging
    | TidFoodLogSavedNotLogged
    | TidFoodSearchAdHocDescription
    | TidFoodSearchAdHocTitle
    | TidFoodSearchAdding
    | TidFoodSearchBarcodeNotFound
    | TidFoodSearchCenterBarcode
    | TidFoodSearchEmptyPrompt
    | TidFoodSearchEnterBarcode
    | TidFoodSearchEnterBarcodePrompt
    | TidFoodSearchEnterManually
    | TidFoodSearchErrorCouldNotReadDate
    | TidFoodSearchErrorScannerStart
    | TidFoodSearchNoCustomFoods
    | TidFoodSearchNoFoods
    | TidFoodSearchNoLoggedFoods
    | TidFoodSearchNoRecents
    | TidFoodSearchOpeningFood
    | TidFoodSearchPromptAll
    | TidFoodSearchPromptCustom
    | TidFoodSearchPromptHistory
    | TidFoodSearchRecent
    | TidFoodSearchResults
    | TidFoodSearchScan
    | TidFoodSearchScopeAll
    | TidFoodSearchScopeBarcode
    | TidFoodSearchScopeCustom
    | TidFoodSearchScopeHistory
    | TidFoodSearchSearching
    | TidFoodSearchStarting
    | TidFoodSearchStartingCamera
    | TidFoodShowLogging
    | TidFoodShowPortion
    | TidGoalSettingsCalories
    | TidGoalSettingsCaloriesHint
    | TidGoalSettingsCaloriesPerDay
    | TidGoalSettingsChangesFromToday
    | TidGoalSettingsDecrease String
    | TidGoalSettingsErrorCaloriesMacros
    | TidGoalSettingsErrorCaloriesPositive
    | TidGoalSettingsErrorInvalidNumbers
    | TidGoalSettingsErrorMacrosExceedCalories String
    | TidGoalSettingsErrorMacrosNonNegative
    | TidGoalSettingsFat
    | TidGoalSettingsIncrease String
    | TidGoalSettingsProtein
    | TidGoalSettingsSave
    | TidGoalSettingsShare String
    | TidGoalSettingsShareFillsRest String
    | TidGoalSettingsStatusDefaultAfter String
    | TidGoalSettingsStatusDefaultForDate
    | TidGoalSettingsStatusSavedActive
    | TidGoalSettingsStatusSavedFrom String
    | TidLibraryBrowseTitle
    | TidLibraryFoodsDescription
    | TidLibraryMealsDescription
    | TidLoginPasswordRequired
    | TidLoginSessionExpired
    | TidLoginSubmit
    | TidLoginSubmitting
    | TidLoginTitle
    | TidMealAddComponent
    | TidMealComponentRequired
    | TidMealComponents
    | TidMealComponentsCount String
    | TidMealDelete
    | TidMealDeleteConfirmDescription
    | TidMealDeleteConfirmTitle
    | TidMealListCreate
    | TidMealNotes
    | TidMealQty
    | TidMealSearchProduct
    | TidMealSearchingFoods
    | TidMealSlotBreakfast
    | TidMealSlotDinner
    | TidMealSlotLateNightSnack
    | TidMealSlotLunch
    | TidMealSlotSnack
    | TidMealTotal
    | TidMealTotalQuantity
    | TidMealTotalUnit
    | TidMealUnknownFood
    | TidMealUpdate
    | TidNavAdmin
    | TidNavAi
    | TidNavApiKeys
    | TidNavBack
    | TidNavDiary
    | TidNavFoods
    | TidNavLibrary
    | TidNavLogout
    | TidNavMeals
    | TidNavMenu
    | TidNavMyFoods
    | TidNavMyMeals
    | TidNavSearch
    | TidNavSearchFoods
    | TidNavSettings
    | TidNotFoundBackToDiary
    | TidNutrientAddedSugars
    | TidNutrientCalcium
    | TidNutrientCarbRich
    | TidNutrientCarbohydrates
    | TidNutrientCarbs
    | TidNutrientCholesterol
    | TidNutrientEnergy
    | TidNutrientFat
    | TidNutrientFatRich
    | TidNutrientFiber
    | TidNutrientFolate
    | TidNutrientIron
    | TidNutrientMagnesium
    | TidNutrientMonounsaturatedFat
    | TidNutrientNutrition
    | TidNutrientOther
    | TidNutrientPhosphorus
    | TidNutrientPolyunsaturatedFat
    | TidNutrientPotassium
    | TidNutrientProtein
    | TidNutrientProteinRich
    | TidNutrientSaturatedFat
    | TidNutrientSodium
    | TidNutrientStarch
    | TidNutrientSugar
    | TidNutrientTableAmount
    | TidNutrientTableNutrient
    | TidNutrientTableUnit
    | TidNutrientTransFat
    | TidNutrientUnavailable
    | TidNutrientVitaminA
    | TidNutrientVitaminB12
    | TidNutrientVitaminB6
    | TidNutrientVitaminC
    | TidNutrientVitaminD
    | TidNutrientVitaminE
    | TidNutrientZinc
    | TidNutritionDetailsAboutReferences
    | TidNutritionDetailsAdviceAddedSugar
    | TidNutritionDetailsAdviceCalcium
    | TidNutritionDetailsAdviceCholesterol
    | TidNutritionDetailsAdviceDefault
    | TidNutritionDetailsAdviceFiber
    | TidNutritionDetailsAdviceIron
    | TidNutritionDetailsAdviceMagnesium
    | TidNutritionDetailsAdvicePotassium
    | TidNutritionDetailsAdviceSaturatedFat
    | TidNutritionDetailsAdviceSodium
    | TidNutritionDetailsAdviceSugar
    | TidNutritionDetailsAdviceTransFat
    | TidNutritionDetailsAdviceUnsaturatedFats
    | TidNutritionDetailsAdviceVitaminB12
    | TidNutritionDetailsAdviceVitaminD
    | TidNutritionDetailsDailyReferenceReached
    | TidNutritionDetailsFats
    | TidNutritionDetailsKnownMinimum
    | TidNutritionDetailsKnownMinimumAmount String
    | TidNutritionDetailsLoggedItemsIncludedOne String
    | TidNutritionDetailsLoggedItemsIncludedOther String
    | TidNutritionDetailsMissingNutrientNotice
    | TidNutritionDetailsNextDay
    | TidNutritionDetailsNoDailyReference
    | TidNutritionDetailsNoData
    | TidNutritionDetailsNoItemsLogged
    | TidNutritionDetailsNoKnownAmount
    | TidNutritionDetailsNoNutrientData
    | TidNutritionDetailsNutrientsToLimit
    | TidNutritionDetailsOverDailyLimit String
    | TidNutritionDetailsOverview
    | TidNutritionDetailsOverviewEmpty
    | TidNutritionDetailsPartialCoverageNotice
    | TidNutritionDetailsPartialData
    | TidNutritionDetailsPreviousDay
    | TidNutritionDetailsReferencesDescription String String String String
    | TidNutritionDetailsRemaining String
    | TidNutritionDetailsToDailyReference String
    | TidNutritionDetailsUnknownOfAmount String
    | TidNutritionDetailsViewReferenceSource
    | TidNutritionDetailsVitaminsMinerals
    | TidRingoBodyNotFound
    | TidRingoBodyUnreachable
    | TidRingoTitleForbidden
    | TidRingoTitleMaintenance
    | TidRingoTitleNotFound
    | TidRingoTitleRateLimited
    | TidRingoTitleServerError
    | TidRingoTitleSignedOut
    | TidRingoTitleUnreachable
    | TidSearchKcalPer100g String
    | TidSettingsAccessTitle
    | TidSettingsAccountTitle
    | TidSettingsApiKeysSummary
    | TidSettingsLanguageTitle
    | TidSettingsPreferencesTitle
    | TidSettingsThemeTitle
    | TidSetupDescription
    | TidSetupPasswordMinLength
    | TidSetupSubmit
    | TidSetupSubmitting
    | TidSetupTitle
    | TidTitleAddToMealSlot String
    | TidTitleAdmin
    | TidTitleAi
    | TidTitleApiKeys
    | TidTitleCalendar
    | TidTitleCreateFood
    | TidTitleCreateMeal
    | TidTitleCreateUser
    | TidTitleDiary
    | TidTitleDiarySettings
    | TidTitleEditFood
    | TidTitleEditLog
    | TidTitleEditMeal
    | TidTitleEditUser
    | TidTitleFood
    | TidTitleGoals
    | TidTitleLibrary
    | TidTitleLogFood
    | TidTitleLogin
    | TidTitleManualFoodLog
    | TidTitleMeal
    | TidTitleMyFoods
    | TidTitleMyMeals
    | TidTitleNutritionDetails
    | TidTitleSearchFoods
    | TidTitleSettings
    | TidTitleSetup
    | TidUiCategoryOverflowMore String
    | TidUiDetailRowLabelSuffix String
    | TidUiRemoveNamed String
    | TidUiRetry
    | TidUiSelectPlaceholder
    | TidUiUnitWithCode String String
    | TidUsersCreateUser
    | TidUsersCredentials
    | TidUsersDisableConfirmDescription
    | TidUsersDisableConfirmTitle
    | TidUsersDisableUser
    | TidUsersDisabling
    | TidUsersDisplayNameRequired
    | TidUsersEnableUser
    | TidUsersEnabling
    | TidUsersInitialPassword
    | TidUsersInitialPasswordRequired
    | TidUsersLoadFailed String
    | TidUsersNewPassword
    | TidUsersNewPasswordRequired
    | TidUsersResetPassword
    | TidUsersResetting
    | TidUsersSectionTitle
