@testset "Radiation over a known interval" begin
    flux = [500.0]
    for durations in ([3600.0], [Hour(1)], [Minute(60)], [Second(3600)], [Dates.canonicalize(Hour(1))])
        @test DurationSumReducer()(flux, durations) ≈ 1.8e6
        @test RadiationEnergy()(flux, durations) ≈ 1.8
    end
    @test RadiationEnergy()([100.0], [Day(1)]) ≈ 8.64
    @test_throws DimensionMismatch RadiationEnergy()(flux, [Hour(1), Hour(2)])
    @test_throws ArgumentError PlantMeteo.timesteps_durations([DateTime(2025, 1, 1)])

    # read_weather and the Open-Meteo adapter infer CompoundPeriods.
    dates = [DateTime(2025, 1, 1, h) for h in 0:23]
    durations = PlantMeteo.timesteps_durations(dates)
    @test positive_duration_seconds(first(durations)) == 3600.0
    weather = Weather([
        Atmosphere(date=t, duration=d, T=25.0, Wind=1.0, Rh=0.6, Ri_PAR_f=100.0)
        for (t, d) in zip(dates, durations)
    ])
    sampler = prepare_weather_sampler(weather)
    window = CalendarWindow(:day; anchor=:current_period, completeness=:strict)
    sampled = sample_weather(sampler, 24; window)
    @test sampled.duration == Day(1)
    @test sampled.Ri_PAR_f ≈ 100.0
    @test sampled.Ri_PAR_q ≈ 8.64
    daily = first(to_daily(weather; radiation_mode=:both))
    @test daily.Ri_PAR_f ≈ sampled.Ri_PAR_f
    @test daily.Ri_PAR_q ≈ sampled.Ri_PAR_q
    @test first(to_daily(weather)).Ri_PAR_f ≈ 8.64
    @test_throws ArgumentError to_daily(weather; radiation_mode=:unknown)
end

@testset "Daily irradiance is weighted by duration" begin
    weather = Weather([
        Atmosphere(date=DateTime(2025, 1, 1, h), duration=d, T=25.0, Wind=1.0, Rh=0.6, Ri_SW_f=f)
        for (h, d, f) in ((0, Hour(6), 400.0), (6, Hour(18), 0.0))
    ])
    daily = first(to_daily(weather; radiation_mode=:flux_mean))
    @test daily.Ri_SW_f ≈ 100.0
    @test !hasproperty(daily, :Ri_SW_q)
    @test first(to_daily(weather; radiation_mode=:both)).Ri_SW_q ≈ 8.64
end

@testset "Read and sample inferred durations" begin
    mktempdir() do directory
        file = joinpath(directory, "hourly.csv")
        write(file, """
            date,T,Wind,Rh,Ri_SW_f
            2025-01-01T10:00:00.000,20.0,1.0,0.6,500.0
            2025-01-01T11:00:00.000,20.0,1.0,0.6,500.0
            """)
        sampler = prepare_weather_sampler(read_weather(file))
        row = sample_weather(sampler, 2; window=RollingWindow(2))
        @test row.duration == Hour(2)
        @test row.Ri_SW_q ≈ 3.6
    end
    for invalid in ("unknown", 0.0, Inf, Hour(-1))
        weather = Weather([Atmosphere(T=20.0, Wind=1.0, Rh=0.6, duration=invalid)])
        @test_throws ErrorException sample_weather(prepare_weather_sampler(weather), 1)
    end
end
